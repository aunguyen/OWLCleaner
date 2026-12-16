import Foundation
import os

/// Reusable scanner: treats each immediate child of every configured root as a
/// cleanable item. The root itself is never an item (SafetyGuard enforces this).
/// System / Trash / Developer modules all configure one of these.
public struct DirectoryJunkScanner: Sendable {

    public struct ScanRoot: Sendable, Equatable {
        public let url: URL
        public let categoryID: String
        /// Location-specific safety rules (in-use windows, owning apps…).
        public let policy: RootPolicy
        public init(url: URL, categoryID: String, policy: RootPolicy = .none) {
            self.url = url
            self.categoryID = categoryID
            self.policy = policy
        }
    }

    /// Location-specific rules that decide when an item found under a root must
    /// be opt-in rather than auto-selected. The default (`.none`) adds no rules;
    /// content-based checks (documents, credentials, sockets…) always apply.
    public struct RootPolicy: Sendable, Equatable {
        /// Bundle-ID prefixes of apps that actively use this location. While any
        /// of them is running, every item here is opt-in (e.g. Xcode → DerivedData).
        public var ownerBundleIDPrefixes: [String]
        /// Match each item's name to running apps (bundle ID / app name). For
        /// per-app folders such as `~/Library/Caches/<bundle id>`.
        public var matchItemsToRunningApps: Bool
        /// Items used more recently than this many seconds ago are opt-in
        /// (something may be using them right now).
        public var activityWindow: TimeInterval?
        /// Items added to the root more recently than this are opt-in (e.g. Trash).
        public var recentlyAddedWindow: TimeInterval?
        /// A location macOS itself manages: Apple (`com.apple.*`) items are opt-in.
        public var isMacOSManaged: Bool
        /// A system-wide location shared by every user account: all items opt-in.
        public var isSharedSystemWide: Bool
        /// Run the content checks (documents, credentials, sockets…) on items here.
        /// Off for the Trash: everything in it is user content the user already
        /// chose to throw away; only the recently-trashed window applies there.
        public var inspectsContents: Bool
        /// Child names to leave out because another module owns them (e.g.
        /// `~/Library/Caches/Homebrew` is a Developer root), so one folder is
        /// never offered twice with two different verdicts.
        public var excludedChildNames: Set<String>

        public init(
            ownerBundleIDPrefixes: [String] = [],
            matchItemsToRunningApps: Bool = false,
            activityWindow: TimeInterval? = nil,
            recentlyAddedWindow: TimeInterval? = nil,
            isMacOSManaged: Bool = false,
            isSharedSystemWide: Bool = false,
            inspectsContents: Bool = true,
            excludedChildNames: Set<String> = []
        ) {
            self.ownerBundleIDPrefixes = ownerBundleIDPrefixes
            self.matchItemsToRunningApps = matchItemsToRunningApps
            self.activityWindow = activityWindow
            self.recentlyAddedWindow = recentlyAddedWindow
            self.isMacOSManaged = isMacOSManaged
            self.isSharedSystemWide = isSharedSystemWide
            self.inspectsContents = inspectsContents
            self.excludedChildNames = excludedChildNames
        }

        public static let none = RootPolicy()
    }

    public let moduleID: String
    public let roots: [ScanRoot]
    public let removalMode: RemovalMode
    public let defaultSelected: Bool

    private let safetyGuard: SafetyGuard

    public init(moduleID: String, roots: [ScanRoot], removalMode: RemovalMode, defaultSelected: Bool) {
        self.moduleID = moduleID
        self.roots = roots
        self.removalMode = removalMode
        self.defaultSelected = defaultSelected
        self.safetyGuard = SafetyGuard(safeRoots: roots.map(\.url))
    }

    public func scan(progress: @Sendable @escaping (Double) -> Void) async -> ModuleScanResult {
        await scan(context: ScanContext(), progress: progress)
    }

    /// Scan every root, profiling and assessing top-level items in parallel.
    ///
    /// Output is deterministic: root order, then child path. The blocking walk
    /// runs on a GCD queue so it never ties up the Swift concurrency pool.
    public func scan(context: ScanContext, progress: @Sendable @escaping (Double) -> Void) async -> ModuleScanResult {
        let (candidates, skipped) = collectCandidates()
        let items = await withCheckedContinuation { (continuation: CheckedContinuation<[CleanupItem], Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: assess(candidates, context: context, progress: progress))
            }
        }
        return ModuleScanResult(moduleID: moduleID, items: items, skipped: skipped)
    }

    // MARK: - Phases

    /// One top-level child that passed the safety guard and is deletable.
    struct Candidate: Sendable {
        let url: URL
        let root: ScanRoot
    }

    /// Phase 1 (sequential, cheap): list each root's children in path order and
    /// apply the SafetyGuard and the deletability gate.
    func collectCandidates() -> (candidates: [Candidate], skipped: [SkippedPath]) {
        let fileManager = FileManager.default
        var candidates: [Candidate] = []
        var skipped: [SkippedPath] = []

        for root in roots {
            let children = ((try? fileManager.contentsOfDirectory(
                at: root.url,
                includingPropertiesForKeys: nil,
                options: []
            )) ?? []).sorted { $0.path < $1.path }

            for child in children where !root.policy.excludedChildNames.contains(child.lastPathComponent) {
                switch safetyGuard.validate(child) {
                case let .allowed(url):
                    // Scope boundary: anything we can't actually delete (root-owned
                    // system caches, etc.) is surfaced as needing elevated access —
                    // never offered as a cleanable item.
                    guard fileManager.isDeletableFile(atPath: url.path) else {
                        skipped.append(SkippedPath(url: url, reason: .needsElevatedAccess))
                        continue
                    }
                    candidates.append(Candidate(url: url, root: root))
                case let .rejected(rejection):
                    let reason: SkipReason = rejection == .denylisted ? .needsElevatedAccess : .outsideSafeRoot
                    skipped.append(SkippedPath(url: child, reason: reason))
                }
            }
        }
        return (candidates, skipped)
    }

    /// Phase 2 (parallel, expensive): one profile walk + assessment per
    /// candidate. Results land in a lock-guarded buffer at the candidate's index,
    /// so the output order never depends on thread scheduling. Progress is
    /// reported per finished child, at most once per percent (≤ 100 callbacks),
    /// and always ends at 1.0.
    func assess(_ candidates: [Candidate], context: ScanContext,
                progress: @Sendable @escaping (Double) -> Void) -> [CleanupItem] {
        let total = candidates.count
        guard total > 0 else {
            progress(1)
            return []
        }

        struct Buffer: Sendable {
            var results: [CleanupItem?]
            var finished = 0
            var reportedPercent = 0
        }
        let buffer = OSAllocatedUnfairLock(initialState: Buffer(results: Array(repeating: nil, count: total)))

        DispatchQueue.concurrentPerform(iterations: total) { index in
            let item = makeItem(candidates[index], context: context)
            buffer.withLock { state in
                state.results[index] = item
                state.finished += 1
                let percent = state.finished * 100 / total
                if percent > state.reportedPercent {
                    state.reportedPercent = percent
                    // Reported under the lock so values arrive in increasing order.
                    progress(Double(state.finished) / Double(total))
                }
            }
        }
        return buffer.withLock { $0.results.compactMap { $0 } }
    }

    /// Re-profile and re-assess one previously scanned item with a fresh context
    /// (used just before cleaning). Nil when it can't be re-checked: it is gone,
    /// now empty, or no longer sits directly in one of this scanner's roots.
    public func reassess(_ item: CleanupItem, context: ScanContext) -> CleanupItem? {
        let parent = SafetyGuard.realPath(item.url.deletingLastPathComponent())
        guard let parent,
              let root = roots.first(where: { $0.categoryID == item.categoryID && SafetyGuard.realPath($0.url) == parent }),
              case .allowed = safetyGuard.validate(item.url)
        else { return nil }
        return makeItem(Candidate(url: item.url, root: root), context: context)
    }

    /// Profile and assess one candidate; nil for empty entries (only noise).
    func makeItem(_ candidate: Candidate, context: ScanContext) -> CleanupItem? {
        let policy = candidate.root.policy
        let profile = ItemProfiler.profile(of: candidate.url, inspectsContents: policy.inspectsContents)
        guard profile.allocatedBytes > 0 else { return nil }
        let warnings = RiskAssessor.assess(profile, categoryID: candidate.root.categoryID,
                                           policy: policy, context: context)
        // Danger ⇒ recoverable: anything that might be irreplaceable goes to the
        // Trash instead of being deleted, even if the user opts in.
        let isDanger = warnings.contains { $0.severity == .danger }
        return CleanupItem(
            url: candidate.url,
            sizeBytes: profile.allocatedBytes,
            categoryID: candidate.root.categoryID,
            moduleID: moduleID,
            removalMode: isDanger ? .trash : removalMode,
            defaultSelected: defaultSelected,   // forced off by CleanupItem when flagged
            note: nil,
            warnings: warnings
        )
    }
}
