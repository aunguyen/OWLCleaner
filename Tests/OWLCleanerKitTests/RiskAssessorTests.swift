import Foundation
import Testing
@testable import OWLCleanerKit

/// Pure rule tests: hand-built profiles, an injected clock, injected running apps.
@Suite("RiskAssessor — cache, temp and trash rules")
struct RiskAssessorTests {

    typealias Policy = DirectoryJunkScanner.RootPolicy

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let minute: TimeInterval = 60
    private let hour: TimeInterval = 3_600
    private let day: TimeInterval = 86_400

    private func profile(_ name: String, lastUsed: Date? = nil, added: Date? = nil, special: Int = 0,
                         findings: [ItemProfile.FindingKind: ItemProfile.Finding] = [:]) -> ItemProfile {
        ItemProfile(url: URL(fileURLWithPath: "/Users/x/Library/Caches/\(name)"), isDirectory: true,
                    allocatedBytes: 1_000, lastUsed: lastUsed, addedToDirectoryDate: added,
                    specialFileCount: special, findings: findings)
    }

    private func assess(_ profile: ItemProfile, _ policy: Policy = .none, category: String = "system.caches",
                        apps: [RunningApp] = []) -> [ItemWarning] {
        RiskAssessor.assess(profile, categoryID: category, policy: policy,
                            context: ScanContext(now: now, runningApps: apps))
    }

    private func kinds(_ warnings: [ItemWarning]) -> [ItemWarning.Kind] { warnings.map(\.kind) }

    // MARK: Content rules

    @Test("ordinary junk carries no warnings")
    func ordinary() {
        #expect(assess(profile("org.swift.swiftpm", lastUsed: now - 30 * day)).isEmpty)
    }

    @Test("user content is danger and cites the count and an example")
    func userContent() {
        let found = profile("build-cli", findings: [.userContent: .init(count: 3, example: "archives/x.patch")])
        let warnings = assess(found)
        #expect(warnings == [ItemWarning(kind: .userContent, severity: .danger,
                                         message: "Contains your files (3 documents, e.g. archives/x.patch)")])
        let one = assess(profile("a", findings: [.userContent: .init(count: 1, example: "a.pdf")]))
        #expect(one.first?.message == "Contains your files (1 document, e.g. a.pdf)")
    }

    @Test("credentials, disk images, live connections and unsaved work are danger")
    func otherContentRules() {
        let creds = assess(profile("a", findings: [.credentials: .init(count: 1, example: ".ssh/id_rsa")]))
        #expect(creds == [.init(kind: .credentials, severity: .danger,
                                message: "Contains keys or credentials (e.g. .ssh/id_rsa)")])

        let vm = assess(profile("a", findings: [.diskImage: .init(count: 1, example: "vm.utm")]))
        #expect(vm == [.init(kind: .diskImage, severity: .danger,
                             message: "Contains a virtual-machine or disk image (e.g. vm.utm)")])

        let pipes = assess(profile("a", special: 2))
        #expect(pipes == [.init(kind: .liveConnection, severity: .danger,
                                message: "A running process is connected through it (2 sockets/pipes)")])
        #expect(assess(profile("a", special: 1)).first?.message == "A running process is connected through it (1 socket/pipe)")

        let saving = assess(profile("a", findings: [.unsavedWork: .init(count: 1, example: "TemporaryItems")]))
        #expect(saving == [.init(kind: .unsavedWork, severity: .danger, message: "Holds an in-progress document save")])
    }

    @Test("sensitive names are danger; ordinary names are not")
    func sensitiveNames() {
        for name in ["Backups", "MyBackup", "login.keychain-cache", "wallet", "credentials-store",
                     "app-secrets", "Passwords", "passwd.cache", "private_key_cache", "Private Key Store",
                     "ssh-agent", "gnupg", "HashiVault", "mnemonic", "my seed phrase",
                     "recovery-key", "LICENSE-cache", "licence"] {
            let warnings = assess(profile(name))
            #expect(warnings == [.init(kind: .sensitiveName, severity: .danger,
                                       message: "Name suggests important data (\"\(name)\")")], "\(name)")
        }
        for name in ["com.brave.Browser", "Google", "clang", "org.swift.swiftpm", "Homebrew"] {
            #expect(assess(profile(name)).isEmpty, "\(name)")
        }
    }

    @Test("a descendant backup folder is a sensitive name; one warning even when the name also matches")
    func backupFolder() {
        let nested = assess(profile("app", findings: [.backupFolder: .init(count: 1, example: "data/Backups")]))
        #expect(nested == [.init(kind: .sensitiveName, severity: .danger,
                                 message: "Name suggests important data (\"data/Backups\")")])
        let both = assess(profile("Backups", findings: [.backupFolder: .init(count: 1, example: "old/backup")]))
        #expect(kinds(both) == [.sensitiveName])
        #expect(both.first?.message == "Name suggests important data (\"Backups\")")
    }

    @Test("inspectsContents: false suppresses every content rule")
    func inspectionOff() {
        let loaded = profile("Backups", special: 3, findings: [
            .userContent: .init(count: 1, example: "a.pdf"),
            .credentials: .init(count: 1, example: "id_rsa"),
            .diskImage: .init(count: 1, example: "x.vmdk"),
            .unsavedWork: .init(count: 1, example: "TemporaryItems"),
            .backupFolder: .init(count: 1, example: "x/backup"),
        ])
        #expect(assess(loaded, Policy(inspectsContents: false)).isEmpty)
        #expect(assess(loaded).filter { $0.severity == .danger }.count == 6)
    }

    // MARK: Costly / running apps

    @Test("installed payloads and device support are caution, whatever the policy")
    func costly() {
        for name in ["ms-playwright", "ms-playwright-mcp", "huggingface", "torch", "whisper", "pypoetry", "pre-commit",
                     "bazel", "Bazel", "selenium", "JetBrains", "com.apple.mediaanalysisd", "com.apple.photoanalysisd"] {
            let warnings = assess(profile(name), Policy(inspectsContents: false))
            #expect(kinds(warnings) == [.costlyToRegenerate], "\(name)")
            #expect(warnings.first?.severity == .caution)
        }
        let symbols = assess(profile("iPhone18,2 26.5"), category: DeveloperModule.deviceSupport.id)
        #expect(kinds(symbols) == [.costlyToRegenerate])
    }

    @Test("an owning app that is running makes every item in the location caution")
    func ownerPrefixes() {
        let policy = Policy(ownerBundleIDPrefixes: ["com.apple.dt.Xcode"])
        let xcode = RunningApp(bundleID: "com.apple.dt.Xcode", name: "Xcode")
        #expect(assess(profile("MyApp-abc"), policy, apps: [xcode])
                == [.init(kind: .appRunning, severity: .caution, message: "Xcode is running — quit it first")])
        #expect(assess(profile("MyApp-abc"), policy, apps: [RunningApp(bundleID: "com.apple.Safari", name: "Safari")]).isEmpty)
        #expect(assess(profile("MyApp-abc"), policy).isEmpty)

        let gradle = Policy(ownerBundleIDPrefixes: ["com.google.android.studio", "com.jetbrains."])
        let idea = RunningApp(bundleID: "com.jetbrains.intellij", name: "IntelliJ IDEA")
        #expect(assess(profile("modules-2"), gradle, apps: [idea]).first?.message == "IntelliJ IDEA is running — quit it first")
        // Case-insensitive, and the bundle ID stands in for a missing name.
        let unnamed = RunningApp(bundleID: "COM.APPLE.DT.XCODE", name: nil)
        #expect(assess(profile("x"), policy, apps: [unnamed]).first?.message == "COM.APPLE.DT.XCODE is running — quit it first")
    }

    @Test("per-app items match running apps by bundle ID (both directions) and by app name")
    func runningAppMatching() {
        let policy = Policy(matchItemsToRunningApps: true)
        let brave = RunningApp(bundleID: "com.brave.Browser", name: "Brave Browser")
        func flagged(_ item: String, _ app: RunningApp) -> Bool {
            kinds(assess(profile(item), policy, apps: [app])) == [.appRunning]
        }
        #expect(flagged("com.brave.Browser", brave))                   // equal
        #expect(flagged("COM.BRAVE.BROWSER", brave))                   // case-insensitive
        #expect(flagged("com.brave.Browser.helper", brave))            // item starts with bundle ID + "."
        #expect(flagged("com.google.GeminiMacOS",                       // bundle ID starts with item + "."
                        RunningApp(bundleID: "com.google.GeminiMacOS.launcher", name: "Gemini")))
        #expect(!flagged("com.google",                                  // …only for 3+ part names
                         RunningApp(bundleID: "com.google.Chrome", name: "Google Chrome")))
        #expect(flagged("zoom.us", RunningApp(bundleID: "us.zoom.xos", name: "zoom.us")))   // app name
        #expect(!flagged("com.brave.BrowserBeta", brave))               // no partial-word match
        #expect(flagged("BraveSoftware", brave))                       // vendor-named folder (Brave's real cache)
        #expect(flagged("instruments4F2A.ktrace",
                        RunningApp(bundleID: "com.apple.dt.Instruments", name: "Instruments")))
        #expect(!flagged("instruments4F2A.ktrace", brave))

        let message = assess(profile("com.brave.Browser"), policy, apps: [brave]).first?.message
        #expect(message == "Brave Browser is running — quit it first")
        // Off unless the policy asks for it.
        #expect(assess(profile("com.brave.Browser"), apps: [brave]).isEmpty)
    }

    @Test("owner and item matches naming the same app give one warning")
    func runningAppDeduplicated() {
        let policy = Policy(ownerBundleIDPrefixes: ["com.apple.dt.Xcode"], matchItemsToRunningApps: true)
        let xcode = RunningApp(bundleID: "com.apple.dt.Xcode", name: "Xcode")
        #expect(kinds(assess(profile("com.apple.dt.Xcode"), policy, apps: [xcode])) == [.appRunning])
    }

    // MARK: Time windows

    @Test("used within the activity window is caution; older, undated or no window is not")
    func activityWindow() {
        let policy = Policy(activityWindow: hour)
        #expect(assess(profile("a", lastUsed: now - 12 * minute), policy)
                == [.init(kind: .inUse, severity: .caution, message: "Used 12 minutes ago — may be in use")])
        #expect(assess(profile("a", lastUsed: now - 2 * hour), policy).isEmpty)
        #expect(assess(profile("a", lastUsed: nil), policy).isEmpty)
        #expect(assess(profile("a", lastUsed: now - minute)).isEmpty)
        // A future date (clock skew) counts as just used.
        #expect(assess(profile("a", lastUsed: now + hour), policy).first?.message == "Used just now — may be in use")
        // $TMPDIR's 3-day window.
        #expect(kinds(assess(profile("a", lastUsed: now - 2 * day), Policy(activityWindow: 3 * day))) == [.inUse])
    }

    @Test("recently trashed is caution; older is not; undated (exFAT/FAT drives) is caution")
    func recentlyTrashed() {
        let policy = Policy(recentlyAddedWindow: 7 * day, inspectsContents: false)
        #expect(assess(profile("a", added: now - 2 * day), policy)
                == [.init(kind: .recentlyTrashed, severity: .caution, message: "Moved to the Trash 2 days ago")])
        #expect(assess(profile("a", added: now - 8 * day), policy).isEmpty)
        // A drive that doesn't record date-added can't prove the item is old.
        #expect(kinds(assess(profile("a", added: nil), policy)) == [.recentlyTrashed])
        // Without a Trash window the date is irrelevant.
        #expect(assess(profile("a", added: nil)).isEmpty)
    }

    @Test("documents or keys inside package checkouts are a caution, not danger and not silent")
    func dependencyContent() {
        let found = profile("MyApp-abc", findings: [.dependencyContent: .init(count: 2, example: "SourcePackages/checkouts/x/fix.patch")])
        let warnings = assess(found)
        #expect(warnings.map(\.severity) == [.caution])
        #expect(kinds(warnings) == [.projectDependency])
        #expect(warnings.first?.message.contains("SourcePackages/checkouts/x/fix.patch") == true)
        #expect(assess(found, Policy(inspectsContents: false)).isEmpty)
    }

    @Test("vendor-named folders match the vendor's running apps; Apple and dotted names never do")
    func vendorFolders() {
        let chrome = RunningApp(bundleID: "com.google.Chrome", name: "Google Chrome")
        let brave = RunningApp(bundleID: "com.brave.Browser", name: "Brave Browser")
        let firefox = RunningApp(bundleID: "org.mozilla.firefox", name: "Firefox")
        let finder = RunningApp(bundleID: "com.apple.finder", name: "Finder")
        #expect(RiskAssessor.matches(itemNamed: "Google", app: chrome))
        #expect(RiskAssessor.matches(itemNamed: "BraveSoftware", app: brave))
        #expect(RiskAssessor.matches(itemNamed: "Mozilla", app: firefox))
        #expect(!RiskAssessor.matches(itemNamed: "Apple", app: finder))
        #expect(!RiskAssessor.matches(itemNamed: "google.cache", app: chrome))   // dotted: bundle-ID rules only
        #expect(!RiskAssessor.matches(itemNamed: "Googler", app: chrome))
        #expect(!RiskAssessor.matches(itemNamed: "Google", app: RunningApp(bundleID: "go.x", name: nil)))

        let warnings = assess(profile("Google", lastUsed: now - 30 * day),
                              Policy(matchItemsToRunningApps: true), apps: [chrome])
        #expect(warnings.map(\.message) == ["Google Chrome is running — quit it first"])
    }

    // MARK: macOS-managed and shared

    @Test("macOS-managed roots flag Apple items and mds only")
    func macOSManaged() {
        let policy = Policy(isMacOSManaged: true)
        let message = "Managed by macOS — may need a restart to rebuild"
        #expect(assess(profile("com.apple.metal"), policy) == [.init(kind: .systemManaged, severity: .caution, message: message)])
        #expect(kinds(assess(profile("mds"), policy)) == [.systemManaged])
        #expect(assess(profile("com.brave.Browser"), policy).isEmpty)
        #expect(assess(profile("com.apple.metal")).isEmpty)
    }

    @Test("sensitive Apple daemon caches are caution anywhere, with one systemManaged warning")
    func appleDaemonCaches() {
        let message = "Used by macOS background services (iCloud, downloads…)"
        for name in ["com.apple.bird", "CloudKit", "com.apple.cloudd", "com.apple.nsurlsessiond",
                     "com.apple.appstore", "com.apple.appstoreagent", "com.apple.SoftwareUpdate",
                     "com.apple.akd", "com.apple.containermanagerd", "com.apple.HomeKit", "com.apple.homed",
                     "FamilyCircle", "com.apple.passd", "com.apple.findmy.fmfcore",
                     "com.apple.iCloudNotificationAgent"] {
            #expect(assess(profile(name)) == [.init(kind: .systemManaged, severity: .caution, message: message)], "\(name)")
        }
        #expect(assess(profile("com.apple.bird"), Policy(isMacOSManaged: true)).count == 1)
        #expect(assess(profile("com.apple.Safari")).isEmpty)
    }

    @Test("system-wide roots flag every item")
    func sharedSystemWide() {
        #expect(assess(profile("anything"), Policy(isSharedSystemWide: true))
                == [.init(kind: .sharedSystemWide, severity: .caution, message: "System-wide cache shared by all users")])
    }

    // MARK: Combination

    @Test("rules accumulate, danger first, in a fixed order")
    func ordering() {
        let policy = Policy(matchItemsToRunningApps: true, activityWindow: hour, isSharedSystemWide: true)
        let busy = profile("com.brave.Browser", lastUsed: now - 5 * minute, special: 1,
                           findings: [.userContent: .init(count: 1, example: "a.pdf")])
        let warnings = assess(busy, policy, apps: [RunningApp(bundleID: "com.brave.Browser", name: "Brave Browser")])
        #expect(kinds(warnings) == [.userContent, .liveConnection, .appRunning, .inUse, .sharedSystemWide])
        #expect(warnings.map(\.severity) == [.danger, .danger, .caution, .caution, .caution])
        // Deterministic: same inputs, same output.
        #expect(warnings == assess(busy, policy, apps: [RunningApp(bundleID: "com.brave.Browser", name: "Brave Browser")]))
    }

    @Test("relative times read naturally")
    func relativeTimes() {
        #expect(RiskAssessor.relativeTime(since: now - 20, now: now) == "just now")
        #expect(RiskAssessor.relativeTime(since: now - minute, now: now) == "1 minute ago")
        #expect(RiskAssessor.relativeTime(since: now - 12 * minute, now: now) == "12 minutes ago")
        #expect(RiskAssessor.relativeTime(since: now - 3 * hour, now: now) == "3 hours ago")
        #expect(RiskAssessor.relativeTime(since: now - day, now: now) == "1 day ago")
        #expect(RiskAssessor.relativeTime(since: now - 2 * day, now: now) == "2 days ago")
        #expect(RiskAssessor.relativeTime(since: now + day, now: now) == "just now")
    }
}
