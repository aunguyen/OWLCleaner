import Foundation
import AppKit
import Observation
import os
import OWLCleanerKit

/// The single source of truth for the UI. Owns the modules, runs scans
/// concurrently off the main actor, tracks selection, and performs cleaning
/// through a SafetyGuard built from the union of every module's safe roots.
@MainActor
@Observable
final class AppModel {

    enum Phase: Equatable {
        case idle
        case scanning
        case results
        case cleaning
        case finished
    }

    /// Flagged items the user asked to select. They stay unselected until the
    /// user confirms the warning alert.
    struct SelectionRequest: Identifiable, Equatable {
        let id = UUID()
        let items: [CleanupItem]
    }

    private(set) var phase: Phase = .idle
    private(set) var progress: Double = 0
    private(set) var results: [ModuleScanResult] = []
    private(set) var lastOutcome: CleanOutcome?
    /// Selected item ids. Only `requestSelection` / `confirmSelection` /
    /// `deselect` change it, so flagged items can never be selected silently.
    private(set) var selection: Set<String> = []
    /// Flagged items waiting for the user's confirmation (drives the alert).
    private(set) var pendingSelection: SelectionRequest?
    /// Mounted local drives, startup disk first.
    private(set) var volumes: [VolumeInfo] = []
    var dryRun = false
    var selectedSidebar: SidebarItem = .smart

    /// Large & Old finder settings; the module is rebuilt from these.
    var largeOldFolder: URL?
    var largeOldMinBytes: Int64 = 100 * 1024 * 1024

    private let baseModules: [any CleanupModule]

    /// Bumped per full scan so late progress callbacks from an older scan are ignored.
    @ObservationIgnored private var scanGeneration = 0
    /// Per-module rescan generations, so a slow, superseded rescan can't land last.
    @ObservationIgnored private var moduleScanGeneration: [String: Int] = [:]
    /// Bumped per volume refresh so a slower, older refresh never overwrites a newer one.
    @ObservationIgnored private var volumeGeneration = 0
    @ObservationIgnored private var volumeMonitor: VolumeMonitor?
    @ObservationIgnored private var delayedVolumeRefresh: Task<Void, Never>?

    init(baseModules: [any CleanupModule] = [SystemJunkModule(), TrashModule(), DeveloperModule()]) {
        self.baseModules = baseModules
    }

    var modules: [any CleanupModule] {
        baseModules + [LargeOldFilesModule(searchRoot: largeOldFolder, minBytes: largeOldMinBytes)]
    }

    // MARK: - Derived state

    func module(id: String) -> (any CleanupModule)? { modules.first { $0.id == id } }

    func result(forModule id: String) -> ModuleScanResult? { results.first { $0.moduleID == id } }

    var allItems: [CleanupItem] { results.flatMap(\.items) }

    func items(forModule id: String) -> [CleanupItem] { result(forModule: id)?.items ?? [] }

    var selectedItems: [CleanupItem] { allItems.filter { selection.contains($0.id) } }

    var totalFoundBytes: Int64 { allItems.reduce(0) { $0 + $1.sizeBytes } }

    var totalSelectedBytes: Int64 { selectedItems.reduce(0) { $0 + $1.sizeBytes } }

    func bytes(forModule id: String) -> Int64 {
        items(forModule: id).reduce(0) { $0 + $1.sizeBytes }
    }

    var hasResults: Bool { !allItems.isEmpty }

    /// Selected items that carry warnings (the user explicitly chose them).
    var selectedFlaggedItems: [CleanupItem] { selectedItems.filter(\.isFlagged) }

    var startupVolume: VolumeInfo? { volumes.first(where: \.isStartup) }

    /// Estimated space the current selection frees on `volume` right away:
    /// only items that are deleted. Items moved to the Trash free nothing until
    /// the Trash is emptied. An estimate — APFS snapshots or files still held
    /// open can keep some space allocated.
    func estimatedReclaimableBytes(on volume: VolumeInfo) -> Int64 {
        let known = volumes
        return selectedItems
            .filter { $0.removalMode == .delete }
            .filter { VolumeInspector.volume(containing: $0.url, in: known)?.id == volume.id }
            .reduce(0) { $0 + $1.sizeBytes }
    }

    // MARK: - Selection (the only way anything becomes selected)

    func isSelected(_ item: CleanupItem) -> Bool { selection.contains(item.id) }

    /// Select `items`: ordinary ones at once; flagged ones only after the user
    /// confirms the warning (they become `pendingSelection`).
    func requestSelection(_ items: [CleanupItem]) {
        // Selection is keyed by path. If the same path is a flagged item in
        // another module, use that one: ticking an unflagged twin must never
        // select a flagged item without its warning.
        let flaggedTwins = flaggedItemsByID
        let gated = items.map { flaggedTwins[$0.id] ?? $0 }
        let (safe, flagged) = SelectionGate.partition(gated, selected: selection)
        for item in safe { selection.insert(item.id) }
        if !flagged.isEmpty {
            pendingSelection = SelectionRequest(items: flagged)
        }
    }

    /// The user accepted the warnings for `request`: select its items (those
    /// still present — something may have been cleaned or rescanned meanwhile).
    func confirmSelection(_ request: SelectionRequest) {
        guard pendingSelection?.id == request.id else { return }
        pendingSelection = nil
        let present = Set(allItems.map(\.id))
        for item in request.items where present.contains(item.id) {
            selection.insert(item.id)
        }
    }

    /// Flagged items by id (the first flagged item for a path wins).
    private var flaggedItemsByID: [String: CleanupItem] {
        Dictionary(allItems.filter(\.isFlagged).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    }

    /// Ids to pre-select: plain junk only, and never a path that is flagged in
    /// any module.
    private func autoSelectableIDs(in items: [CleanupItem]) -> Set<String> {
        let flagged = Set(allItems.filter(\.isFlagged).map(\.id))
        return Set(items.filter { $0.defaultSelected && !$0.isFlagged && !flagged.contains($0.id) }.map(\.id))
    }

    func cancelSelection() {
        pendingSelection = nil
    }

    func deselect(_ items: [CleanupItem]) {
        for item in items { selection.remove(item.id) }
    }

    // MARK: - Scan context

    /// Snapshot of the apps the user is running, so the scan can flag caches
    /// that belong to them. Background-only daemons are left out.
    func scanContext() -> ScanContext {
        let apps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular || $0.activationPolicy == .accessory }
            .map { RunningApp(bundleID: $0.bundleIdentifier, name: $0.localizedName) }
        return ScanContext(now: Date(), runningApps: apps)
    }

    // MARK: - Volumes

    /// Re-read drive capacities off the main actor.
    func refreshVolumes() async {
        volumeGeneration += 1
        let generation = volumeGeneration
        let fresh = await Task.detached(priority: .utility) {
            VolumeInspector.mountedVolumes()
        }.value
        guard generation == volumeGeneration else { return }
        if fresh != volumes { volumes = fresh }
    }

    /// Start keeping `volumes` current: now, on mount / unmount / rename, and
    /// every 60 s. Safe to call repeatedly (views can be recreated).
    func startVolumeMonitoring() {
        guard volumeMonitor == nil else { return }
        volumeMonitor = VolumeMonitor(interval: .seconds(60)) { [weak self] in
            guard let self else { return }
            Task { await self.refreshVolumes() }
        }
        Task { await refreshVolumes() }
    }

    /// APFS releases deleted space asynchronously; look again shortly after a clean.
    private func scheduleDelayedVolumeRefresh() {
        delayedVolumeRefresh?.cancel()
        delayedVolumeRefresh = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.refreshVolumes()
        }
    }

    // MARK: - Actions

    func scan() async {
        scanGeneration += 1
        for id in moduleScanGeneration.keys { moduleScanGeneration[id, default: 0] += 1 }
        let generation = scanGeneration
        phase = .scanning
        progress = 0
        results = []
        selection = []
        pendingSelection = nil
        lastOutcome = nil

        let mods = modules
        let context = scanContext()
        let tracker = ScanProgressTracker(moduleCount: mods.count)
        var collected: [ModuleScanResult] = []

        await withTaskGroup(of: (Int, ModuleScanResult).self) { group in
            for (index, module) in mods.enumerated() {
                group.addTask {
                    let result = await module.scan(context: context) { fraction in
                        let overall = tracker.report(fraction, forModule: index)
                        // A real MainActor job (not a raw main-queue block): it is
                        // correctly isolated even under the self-test's dispatchMain().
                        Task { @MainActor in
                            self.applyProgress(overall, generation: generation)
                        }
                    }
                    return (index, result)
                }
            }
            for await (index, result) in group {
                collected.append(result)
                results = collected   // stream in so the gauge total grows live
                applyProgress(tracker.report(1, forModule: index), generation: generation)
            }
        }

        // Preserve module declaration order for stable display.
        let order = Dictionary(uniqueKeysWithValues: mods.enumerated().map { ($1.id, $0) })
        results = collected.sorted { (order[$0.moduleID] ?? 0) < (order[$1.moduleID] ?? 0) }
        // Only plain junk is pre-selected; anything flagged stays opt-in.
        selection = autoSelectableIDs(in: allItems)
        progress = 1
        phase = .results
        await refreshVolumes()
    }

    /// Overall progress only ever moves forward, and only for the current scan.
    private func applyProgress(_ value: Double, generation: Int) {
        guard generation == scanGeneration, phase == .scanning, value.isFinite else { return }
        let clamped = min(max(value, 0), 1)
        if clamped > progress { progress = clamped }
    }

    /// Re-scan a single module (used after the user picks a Large & Old folder).
    func scanModule(_ id: String) async {
        guard let module = module(id: id) else { return }
        moduleScanGeneration[id, default: 0] += 1
        let generation = moduleScanGeneration[id]
        let result = await module.scan(context: scanContext()) { _ in }
        // A newer rescan of this module (e.g. a different folder) or a full scan
        // started meanwhile: these results are stale, drop them.
        guard moduleScanGeneration[id] == generation else { return }

        // Forget choices made on this module's previous results: a re-found
        // item must be chosen (and, if flagged, confirmed) again.
        selection.subtract(items(forModule: id).map(\.id))
        if pendingSelection?.items.contains(where: { $0.moduleID == id }) == true {
            pendingSelection = nil
        }

        var updated = results.filter { $0.moduleID != id }
        updated.append(result)
        let order = Dictionary(uniqueKeysWithValues: modules.enumerated().map { ($1.id, $0) })
        results = updated.sorted { (order[$0.moduleID] ?? 0) < (order[$1.moduleID] ?? 0) }
        selection.formUnion(autoSelectableIDs(in: result.items))
        if phase == .idle || phase == .finished { phase = .results }
        await refreshVolumes()
    }

    /// Set the Large & Old search folder and scan it.
    func chooseLargeOldFolder(_ url: URL) async {
        largeOldFolder = url
        await scanModule("largeold")
    }

    func clean(filterModuleID: String? = nil) async {
        let selected = selectedItems.filter { filterModuleID == nil || $0.moduleID == filterModuleID }
        guard !selected.isEmpty, phase != .cleaning else { return }
        pendingSelection = nil
        phase = .cleaning

        let dry = dryRun
        let mods = modules
        // Fresh snapshot: an app may have started since the scan.
        let context = scanContext()

        // Clean each module's items with that module's own guard: cache modules
        // keep the default denylist; Large & Old trashes user files in its folder.
        let outcome = await Task.detached { () -> CleanOutcome in
            var accumulated = CleanOutcome()
            for module in mods {
                let group = selected.filter { $0.moduleID == module.id }
                guard !group.isEmpty else { continue }
                // Last check: anything riskier now than when reviewed is held back.
                let (proceed, heldBack) = CleanPreflight.check(group, in: module, context: context)
                accumulated.heldBack += heldBack
                guard !proceed.isEmpty else { continue }
                let result = Cleaner(safetyGuard: module.cleaningGuard()).clean(proceed, dryRun: dry)
                accumulated.removed += result.removed
                accumulated.freedBytes += result.freedBytes
                accumulated.failures += result.failures
                accumulated.trashedCount += result.trashedCount
                accumulated.trashedBytes += result.trashedBytes
            }
            return accumulated
        }.value

        lastOutcome = outcome
        // Held-back items changed since review: unselect them so they are not
        // retried blindly; a rescan shows them with their new warnings.
        selection.subtract(outcome.heldBack.map(\.url.path))
        if !dry {
            // Drop cleaned items from the displayed results and selection.
            let removed = Set(outcome.removed.map(\.path))
            results = results.map { result in
                ModuleScanResult(
                    moduleID: result.moduleID,
                    items: result.items.filter { !removed.contains($0.url.path) },
                    skipped: result.skipped
                )
            }
            selection = selection.filter { !removed.contains($0) }  // item ids are paths
        }
        phase = .finished

        await refreshVolumes()
        if !dry { scheduleDelayedVolumeRefresh() }
    }

    func reset() {
        phase = .idle
        progress = 0
        results = []
        selection = []
        pendingSelection = nil
        lastOutcome = nil
    }
}

/// Sidebar destinations: an aggregate "Smart" view plus one per module id.
enum SidebarItem: Hashable {
    case smart
    case module(String)
}

/// Per-module scan progress, written from scanner threads. Each module's
/// fraction only moves forward; `report` returns the mean across modules.
final class ScanProgressTracker: Sendable {
    private let fractions: OSAllocatedUnfairLock<[Double]>

    init(moduleCount: Int) {
        fractions = OSAllocatedUnfairLock(initialState: Array(repeating: 0, count: max(moduleCount, 1)))
    }

    func report(_ fraction: Double, forModule index: Int) -> Double {
        fractions.withLock { values in
            if values.indices.contains(index), fraction.isFinite {
                values[index] = max(values[index], min(max(fraction, 0), 1))
            }
            return values.reduce(0, +) / Double(values.count)
        }
    }
}
