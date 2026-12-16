import Foundation
import Testing
@testable import OWLCleanerKit

@Suite("DirectoryJunkScanner — risk wiring, policies and parallel scanning")
struct ScannerRiskTests {

    private let hour: TimeInterval = 3_600
    private let day: TimeInterval = 86_400

    private func scanner(_ roots: [DirectoryJunkScanner.ScanRoot]) -> DirectoryJunkScanner {
        DirectoryJunkScanner(moduleID: "system", roots: roots, removalMode: .delete, defaultSelected: true)
    }

    @Test("danger ⇒ moved to Trash and opt-in; caution ⇒ deleted but opt-in; ordinary ⇒ auto")
    func severityDecidesSelectionAndRemoval() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/build-cli/archives/app-uncommitted-20261217.patch", bytes: 4_000)
        box.makeFile("Caches/build-cli/dd-x27/Build/out.o", bytes: 9_000)
        box.makeFile("Caches/ms-playwright/chromium/chrome", bytes: 5_000)
        box.makeFile("Caches/clang/ModuleCache/a.pcm", bytes: 5_000)

        let root = DirectoryJunkScanner.ScanRoot(url: caches, categoryID: SystemJunkModule.userCaches.id,
                                                 policy: SystemJunkModule.userCachesPolicy)
        // Two hours from now: nothing here was used within the 1-hour window.
        let result = await scanner([root]).scan(context: ScanContext(now: Date() + 2 * hour)) { _ in }
        let byName = Dictionary(uniqueKeysWithValues: result.items.map { ($0.displayName, $0) })

        let buildCLI = byName["build-cli"]
        #expect(buildCLI?.highestSeverity == .danger)
        #expect(buildCLI?.warnings.first?.message == "Contains your files (1 document, e.g. archives/app-uncommitted-20261217.patch)")
        #expect(buildCLI?.removalMode == .trash)
        #expect(buildCLI?.defaultSelected == false)

        let playwright = byName["ms-playwright"]
        #expect(playwright?.highestSeverity == .caution)
        #expect(playwright?.removalMode == .delete)
        #expect(playwright?.defaultSelected == false)

        let clang = byName["clang"]
        #expect(clang?.warnings.isEmpty == true)
        #expect(clang?.removalMode == .delete)
        #expect(clang?.defaultSelected == true)
        #expect(result.items.allSatisfy { $0.note == nil })
    }

    @Test("the activity window is measured from the context's clock")
    func activityWindowUsesContextClock() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/clang/ModuleCache/a.pcm", bytes: 5_000)
        let root = DirectoryJunkScanner.ScanRoot(url: caches, categoryID: "system.caches",
                                                 policy: SystemJunkModule.userCachesPolicy)

        let justNow = await scanner([root]).scan(context: ScanContext(now: Date())) { _ in }
        #expect(justNow.items.first?.warnings.map(\.kind) == [.inUse])
        #expect(justNow.items.first?.defaultSelected == false)

        let later = await scanner([root]).scan(context: ScanContext(now: Date() + 2 * hour)) { _ in }
        #expect(later.items.first?.warnings.isEmpty == true)
        #expect(later.items.first?.defaultSelected == true)
    }

    @Test("a running app's own cache is opt-in")
    func runningAppCache() async {
        let box = TempSandbox()
        let caches = box.makeDir("Caches")
        box.makeFile("Caches/com.brave.Browser/Cache_Data/f_000001", bytes: 5_000)
        let root = DirectoryJunkScanner.ScanRoot(url: caches, categoryID: "system.caches",
                                                 policy: SystemJunkModule.userCachesPolicy)
        let context = ScanContext(now: Date() + 2 * hour,
                                  runningApps: [RunningApp(bundleID: "com.brave.Browser", name: "Brave Browser")])
        let result = await scanner([root]).scan(context: context) { _ in }
        #expect(result.items.first?.warnings.first?.message == "Brave Browser is running — quit it first")
        #expect(result.items.first?.defaultSelected == false)
    }

    @Test("a folder with a live named pipe is danger; a bare pipe (0 bytes) is never offered")
    func livePipes() async {
        let box = TempSandbox()
        let temp = box.makeDir("T")
        box.makeFile("T/com.example.agent/state.bin", bytes: 3_000)
        box.makeFIFO("T/com.example.agent/ipc")
        box.makeFIFO("T/xcrun-IBTOOLD-pipe")
        let root = DirectoryJunkScanner.ScanRoot(url: temp, categoryID: SystemJunkModule.temp.id)

        let result = await scanner([root]).scan(context: ScanContext(now: Date() + 10 * day)) { _ in }
        #expect(result.items.map(\.displayName) == ["com.example.agent"])
        #expect(result.items.first?.warnings.map(\.kind) == [.liveConnection])
        #expect(result.items.first?.removalMode == .trash)
    }

    @Test("Trash: contents are not inspected; only the recently-trashed window applies")
    func trashSkipsContentRules() async {
        let box = TempSandbox()
        let trash = box.makeDir("Trash")
        box.makeFile("Trash/report.pdf", bytes: 4_000)
        box.makeFile("Trash/old-keys/id_rsa", bytes: 1_000)
        let module = TrashModule(roots: [.init(url: trash, categoryID: TrashModule.bins.id,
                                               policy: TrashModule.trashPolicy)])

        let fresh = await module.scan(context: ScanContext(now: Date() + day)) { _ in }
        #expect(fresh.items.count == 2)
        #expect(fresh.items.allSatisfy { $0.warnings.map(\.kind) == [.recentlyTrashed] })
        #expect(fresh.items.allSatisfy { $0.removalMode == .delete && !$0.defaultSelected })
        #expect(fresh.items.first?.warnings.first?.message == "Moved to the Trash 1 day ago")

        let weekLater = await module.scan(context: ScanContext(now: Date() + 8 * day)) { _ in }
        #expect(weekLater.items.allSatisfy { $0.warnings.isEmpty && $0.defaultSelected && $0.removalMode == .delete })
    }

    // MARK: Standard policies (spec 4.3)

    @Test("System & App Junk roots carry their policies")
    func systemPolicies() throws {
        let home = SystemPaths.home.path
        let roots = SystemJunkModule.standardRoots()
        let caches = try #require(roots.first { $0.url.path == home + "/Library/Caches" })
        #expect(caches.policy.matchItemsToRunningApps)
        #expect(caches.policy.activityWindow == hour)
        #expect(!caches.policy.isMacOSManaged && !caches.policy.isSharedSystemWide && caches.policy.inspectsContents)

        let logs = try #require(roots.first { $0.url.path == home + "/Library/Logs" })
        #expect(logs.policy == .none)

        let temp = try #require(roots.first { $0.url.lastPathComponent == "T" })
        #expect(temp.policy.matchItemsToRunningApps)
        #expect(temp.policy.activityWindow == 3 * day)
        #expect(!temp.policy.isMacOSManaged)

        let darwinCache = try #require(roots.first { $0.url.lastPathComponent == "C" })
        #expect(darwinCache.policy.matchItemsToRunningApps)
        #expect(darwinCache.policy.activityWindow == hour)
        #expect(darwinCache.policy.isMacOSManaged)

        let shared = try #require(roots.first { $0.url.path == "/Library/Caches" })
        #expect(shared.policy.isSharedSystemWide)
    }

    @Test("Trash roots: 7-day recently-trashed window, contents not inspected")
    func trashPolicies() {
        let roots = TrashModule.standardRoots()
        #expect(!roots.isEmpty)
        #expect(roots.allSatisfy { $0.policy.recentlyAddedWindow == 7 * day })
        #expect(roots.allSatisfy { !$0.policy.inspectsContents })
    }

    @Test("Developer roots carry their owners and activity windows")
    func developerPolicies() throws {
        let roots = DeveloperModule.standardRoots()
        func root(_ suffix: String) throws -> DirectoryJunkScanner.ScanRoot {
            try #require(roots.first { $0.url.path.hasSuffix(suffix) })
        }
        let derived = try root("Xcode/DerivedData")
        #expect(derived.policy.ownerBundleIDPrefixes == ["com.apple.dt.Xcode"])
        #expect(derived.policy.activityWindow == hour)

        for platform in ["iOS", "watchOS", "tvOS"] {
            let support = try root("Xcode/\(platform) DeviceSupport")
            #expect(support.policy.ownerBundleIDPrefixes == ["com.apple.dt.Xcode"])
            #expect(support.policy.activityWindow == nil)
        }

        let simulators = try root("CoreSimulator/Caches")
        #expect(Set(simulators.policy.ownerBundleIDPrefixes) == ["com.apple.dt.Xcode", "com.apple.iphonesimulator"])

        for cache in [".npm/_cacache", "Caches/Yarn", "Caches/pip", "Caches/Homebrew", "Caches/CocoaPods"] {
            let packages = try root(cache)
            #expect(packages.policy.activityWindow == hour, "\(cache)")
            #expect(packages.policy.ownerBundleIDPrefixes.isEmpty, "\(cache)")
        }

        let gradle = try root(".gradle/caches")
        #expect(Set(gradle.policy.ownerBundleIDPrefixes) == ["com.google.android.studio", "com.jetbrains."])
        #expect(gradle.policy.activityWindow == hour)
    }

    // MARK: Parallel scanning (spec 4.5)

    /// A deliberately sequential re-implementation of the scan, used as the oracle.
    private func sequentialReference(_ roots: [DirectoryJunkScanner.ScanRoot], context: ScanContext)
        -> (items: [CleanupItem], skipped: [SkippedPath]) {
        let guardrail = SafetyGuard(safeRoots: roots.map(\.url))
        var items: [CleanupItem] = []
        var skipped: [SkippedPath] = []
        for root in roots {
            let children = ((try? FileManager.default.contentsOfDirectory(at: root.url, includingPropertiesForKeys: nil)) ?? [])
                .sorted { $0.path < $1.path }
            for child in children {
                guard case let .allowed(url) = guardrail.validate(child) else {
                    skipped.append(SkippedPath(url: child, reason: .outsideSafeRoot))
                    continue
                }
                guard FileManager.default.isDeletableFile(atPath: url.path) else {
                    skipped.append(SkippedPath(url: url, reason: .needsElevatedAccess))
                    continue
                }
                let profile = ItemProfiler.profile(of: url, inspectsContents: root.policy.inspectsContents)
                guard profile.allocatedBytes > 0 else { continue }
                let warnings = RiskAssessor.assess(profile, categoryID: root.categoryID, policy: root.policy, context: context)
                let danger = warnings.contains { $0.severity == .danger }
                items.append(CleanupItem(url: url, sizeBytes: profile.allocatedBytes, categoryID: root.categoryID,
                                         moduleID: "system", removalMode: danger ? .trash : .delete,
                                         defaultSelected: true, warnings: warnings))
            }
        }
        return (items, skipped)
    }

    private func makeMixedTree(_ box: TempSandbox) -> [DirectoryJunkScanner.ScanRoot] {
        let kinds = ["plain", "doc", "pipe", "empty", "file", "creds", "nested"]
        var roots: [DirectoryJunkScanner.ScanRoot] = []
        for (r, policy) in [SystemJunkModule.userCachesPolicy, .none, TrashModule.trashPolicy].enumerated() {
            let root = box.makeDir("root\(r)")
            for i in 0..<40 {
                let name = "item-\(String(format: "%02d", (i * 7) % 40))-\(kinds[i % kinds.count])"
                switch kinds[i % kinds.count] {
                case "plain": box.makeFile("root\(r)/\(name)/data.bin", bytes: 1_000 + i * 10)
                case "doc": box.makeFile("root\(r)/\(name)/sub/report.pdf", bytes: 2_000)
                case "pipe":
                    box.makeFile("root\(r)/\(name)/state.bin", bytes: 1_500)
                    box.makeFIFO("root\(r)/\(name)/ipc")
                case "empty": box.makeDir("root\(r)/\(name)")
                case "file": box.makeFile("root\(r)/\(name).bin", bytes: 3_000)
                case "creds": box.makeFile("root\(r)/\(name)/.ssh/id_ed25519", bytes: 500)
                default: box.makeFile("root\(r)/\(name)/a/b/c/d/e.bin", bytes: 700)
                }
            }
            roots.append(.init(url: root, categoryID: "cat\(r)", policy: policy))
        }
        return roots
    }

    @Test("parallel scan returns the same items, in the same order, as a sequential reference")
    func parallelMatchesSequential() async {
        let box = TempSandbox()
        let roots = makeMixedTree(box)
        let context = ScanContext(now: Date() + 2 * hour,
                                  runningApps: [RunningApp(bundleID: "com.example.app", name: "Example")])

        let parallel = await scanner(roots).scan(context: context) { _ in }
        let reference = sequentialReference(roots, context: context)

        let emptyPerRoot = (0..<40).filter { $0 % 7 == 3 }.count
        #expect(parallel.items.count == 3 * (40 - emptyPerRoot))   // empty folders are dropped
        #expect(parallel.items == reference.items)
        #expect(parallel.skipped == reference.skipped)
        // Root order, then child path.
        let expectedOrder = parallel.items.sorted {
            ($0.categoryID, $0.url.path) < ($1.categoryID, $1.url.path)
        }
        #expect(parallel.items.map(\.id) == expectedOrder.map(\.id))
        // Repeatable.
        let again = await scanner(roots).scan(context: context) { _ in }
        #expect(again.items == parallel.items)
        // Sanity: the mix actually exercised the rules.
        #expect(parallel.items.contains { $0.highestSeverity == .danger })
        #expect(parallel.items.contains { $0.removalMode == .trash })
        #expect(parallel.items.contains { $0.defaultSelected })
    }

    @Test("progress is throttled (≤ 100 callbacks), never goes backwards and ends at 1")
    func progressIsThrottled() async {
        let box = TempSandbox()
        let root = box.makeDir("Many")
        for i in 0..<250 { box.makeFile("Many/entry-\(i).bin", bytes: 100) }
        let recorder = ProgressRecorder()

        let result = await scanner([.init(url: root, categoryID: "c")]).scan(context: ScanContext(), progress: recorder.callback)
        let values = recorder.recorded

        #expect(result.items.count == 250)
        #expect(!values.isEmpty && values.count <= 100)
        #expect(zip(values, values.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(values.last == 1)
    }

    @Test("an empty scan still reports completion once")
    func progressWhenEmpty() async {
        let box = TempSandbox()
        let recorder = ProgressRecorder()
        _ = await scanner([.init(url: box.makeDir("Empty"), categoryID: "c")])
            .scan(context: ScanContext(), progress: recorder.callback)
        #expect(recorder.recorded == [1])
    }
}
