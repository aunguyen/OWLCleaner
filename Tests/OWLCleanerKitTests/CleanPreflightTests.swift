import Foundation
import Testing
@testable import OWLCleanerKit

/// The verdicts a user reviewed can go stale before they press Clean. These
/// tests pin the last check: anything that became riskier is held back.
@Suite("CleanPreflight — re-check right before cleaning; overlap exclusion")
struct CleanPreflightTests {

    private let hour: TimeInterval = 3_600
    private let later = Date() + 2 * 3_600   // outside the 1-hour activity window

    private func module(_ roots: [DirectoryJunkScanner.ScanRoot]) -> SystemJunkModule {
        SystemJunkModule(roots: roots)
    }

    private func cachesRoot(_ url: URL) -> DirectoryJunkScanner.ScanRoot {
        .init(url: url, categoryID: SystemJunkModule.userCaches.id, policy: SystemJunkModule.userCachesPolicy)
    }

    @Test("an app launched after the scan holds its cache back instead of deleting it")
    func appStartedSinceScan() async throws {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/com.google.Chrome/Cache/f_1", bytes: 5_000)
        box.makeFile("Caches/org.idle.app/data.bin", bytes: 5_000)
        let mod = module([cachesRoot(caches)])

        let scanned = await mod.scan(context: ScanContext(now: later)) { _ in }
        #expect(scanned.items.allSatisfy { $0.defaultSelected })   // nothing running at scan time

        let chrome = RunningApp(bundleID: "com.google.Chrome", name: "Google Chrome")
        let (proceed, heldBack) = CleanPreflight.check(scanned.items, in: mod,
                                                        context: ScanContext(now: later, runningApps: [chrome]))
        #expect(proceed.map(\.displayName) == ["org.idle.app"])
        let reason = try #require(heldBack.first?.reason)
        #expect(heldBack.count == 1)
        #expect(reason.contains("Google Chrome is running"))
        #expect(reason.contains("Rescan"))
    }

    @Test("a document written into a cache after the scan holds it back")
    func newContentSinceScan() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/tool/build/out.o", bytes: 5_000)
        let mod = module([cachesRoot(caches)])
        let scanned = await mod.scan(context: ScanContext(now: later)) { _ in }
        #expect(scanned.items.first?.isFlagged == false)

        box.makeFile("Caches/tool/archives/uncommitted.patch", bytes: 1_000)
        let (proceed, heldBack) = CleanPreflight.check(scanned.items, in: mod, context: ScanContext(now: later))
        #expect(proceed.isEmpty)
        #expect(heldBack.first?.reason.contains("Contains your files") == true)
    }

    @Test("an item the user confirmed at the same risk proceeds exactly as reviewed")
    func confirmedSameRiskProceeds() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/build-cli/archives/x.patch", bytes: 5_000)
        let mod = module([cachesRoot(caches)])
        let scanned = await mod.scan(context: ScanContext(now: later)) { _ in }
        let item = scanned.items[0]
        #expect(item.highestSeverity == .danger)

        let (proceed, heldBack) = CleanPreflight.check([item], in: mod, context: ScanContext(now: later))
        #expect(heldBack.isEmpty)
        #expect(proceed == [item])
        #expect(proceed.first?.removalMode == .trash)
    }

    @Test("caution → danger since review is held back; risk that dropped proceeds")
    func escalationOnly() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/tool/build/out.o", bytes: 5_000)
        let mod = module([cachesRoot(caches)])

        // Reviewed while "in use" (caution), then a document appears: now danger.
        let reviewed = await mod.scan(context: ScanContext(now: Date())) { _ in }
        #expect(reviewed.items.first?.highestSeverity == .caution)
        box.makeFile("Caches/tool/notes.pdf", bytes: 1_000)
        #expect(CleanPreflight.check(reviewed.items, in: mod, context: ScanContext(now: Date())).heldBack.count == 1)

        // Reviewed in use, cleaned later when idle: lower risk proceeds.
        try? FileManager.default.removeItem(at: box.url("Caches/tool/notes.pdf"))
        let (proceed, heldBack) = CleanPreflight.check(reviewed.items, in: mod, context: ScanContext(now: later))
        #expect(heldBack.isEmpty)
        #expect(proceed.count == 1)
    }

    @Test("a confirmed caution that gains a new kind of warning (its app started) is held back")
    func newWarningKindAtSameSeverity() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/ms-playwright/chromium/chrome", bytes: 5_000)
        var policy = SystemJunkModule.userCachesPolicy
        policy.ownerBundleIDPrefixes = ["com.example.tool"]
        let mod = module([.init(url: caches, categoryID: SystemJunkModule.userCaches.id, policy: policy)])

        let reviewed = await mod.scan(context: ScanContext(now: later)) { _ in }
        #expect(reviewed.items.first?.warnings.map(\.kind) == [.costlyToRegenerate])

        let tool = RunningApp(bundleID: "com.example.tool", name: "Tool")
        let (proceed, heldBack) = CleanPreflight.check(reviewed.items, in: mod,
                                                        context: ScanContext(now: later, runningApps: [tool]))
        #expect(proceed.isEmpty)
        #expect(heldBack.first?.reason.contains("Tool is running") == true)
    }

    @Test("an item that vanished or can't be re-checked proceeds to the Cleaner (which still guards it)")
    func vanishedProceeds() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/gone/x.bin", bytes: 5_000)
        let mod = module([cachesRoot(caches)])
        let scanned = await mod.scan(context: ScanContext(now: later)) { _ in }
        try? FileManager.default.removeItem(at: box.url("Caches/gone"))
        let (proceed, heldBack) = CleanPreflight.check(scanned.items, in: mod, context: ScanContext(now: later))
        #expect(proceed.count == 1)
        #expect(heldBack.isEmpty)
    }

    @Test("reassess finds the item's own root among roots sharing a category")
    func reassessPicksTheRightRoot() async {
        let box = TempSandbox()
        let temp = box.makeDir("T"), cache = box.makeDir("C")
        box.makeFile("C/com.apple.thing/x.bin", bytes: 5_000)
        let mod = module([
            .init(url: temp, categoryID: SystemJunkModule.temp.id, policy: SystemJunkModule.tempPolicy),
            .init(url: cache, categoryID: SystemJunkModule.temp.id, policy: SystemJunkModule.darwinCachePolicy),
        ])
        let scanned = await mod.scan(context: ScanContext(now: later)) { _ in }
        let item = scanned.items[0]
        // The C root's macOS-managed rule must be the one applied on re-check.
        #expect(item.warnings.map(\.kind) == [.systemManaged])
        #expect(mod.reassess(item, context: ScanContext(now: later))?.warnings == item.warnings)
    }

    @Test("Large & Old: a file modified after the scan is held back")
    func largeOldModifiedSinceScan() async throws {
        let box = TempSandbox()
        let folder = box.makeDir("Downloads")
        let file = box.makeFile("Downloads/big.zip", bytes: 20_000)
        try FileManager.default.setAttributes([.modificationDate: Date() - 90 * 86_400], ofItemAtPath: file.path)
        // Sandbox lives under /private/var/folders: inject locations so only the
        // modification-date rule is in play.
        let mod = LargeOldFilesModule(searchRoot: folder, minBytes: 10_000, olderThanDays: nil, maxResults: 300,
                                      blockedPaths: [], locations: .init(home: box.root, systemDataRoots: []))
        let scanned = await mod.scan(context: ScanContext()) { _ in }
        #expect(scanned.items.first?.isFlagged == false)

        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
        let (proceed, heldBack) = CleanPreflight.check(scanned.items, in: mod, context: ScanContext())
        #expect(proceed.isEmpty)
        #expect(heldBack.first?.reason.contains("Modified") == true)
    }

    // MARK: Overlap

    @Test("an excluded child is never offered by that root")
    func excludedChildNames() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/Homebrew/downloads/x.tar.gz", bytes: 5_000)
        box.makeFile("Caches/org.app/x.bin", bytes: 5_000)
        var policy = SystemJunkModule.userCachesPolicy
        policy.excludedChildNames = ["Homebrew"]
        let result = await module([.init(url: caches, categoryID: SystemJunkModule.userCaches.id, policy: policy)])
            .scan(context: ScanContext(now: later)) { _ in }
        #expect(result.items.map(\.displayName) == ["org.app"])
        #expect(result.skipped.isEmpty)
    }

    @Test("~/Library/Caches leaves the Developer module's package caches to it")
    func standardCachesExcludeDeveloperRoots() throws {
        let home = SystemPaths.home.path
        let caches = try #require(SystemJunkModule.standardRoots().first { $0.url.path == home + "/Library/Caches" })
        #expect(caches.policy.excludedChildNames == ["Yarn", "pip", "Homebrew", "CocoaPods"])
    }
}
