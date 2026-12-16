import Foundation
import Testing
@testable import OWLCleanerKit

@Suite("Large & Old — per-file warnings and the protected-path hard block")
struct LargeOldRiskTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400
    private let locations = RiskAssessor.UserFileLocations(
        home: URL(fileURLWithPath: "/Users/test"),
        systemDataRoots: RiskAssessor.UserFileLocations.systemRootPaths.map { URL(fileURLWithPath: $0) }
    )

    private func warnings(_ path: String, modifiedDaysAgo: Double = 90, ubiquitous: Bool = false) -> [ItemWarning] {
        RiskAssessor.assessUserFile(at: URL(fileURLWithPath: path), modified: now - modifiedDaysAgo * day,
                                    isUbiquitous: ubiquitous, now: now, locations: locations)
    }

    private func kinds(_ path: String, modifiedDaysAgo: Double = 90, ubiquitous: Bool = false) -> [ItemWarning.Kind] {
        warnings(path, modifiedDaysAgo: modifiedDaysAgo, ubiquitous: ubiquitous).map(\.kind)
    }

    @Test("an old file in the user's own folders has no warnings")
    func ordinaryFile() {
        #expect(kinds("/Users/test/Downloads/Xcode_26.xip").isEmpty)
        #expect(kinds("/Users/test/Movies/holiday.mp4").isEmpty)
        #expect(kinds("/Users/test/Downloads/installer.dmg").isEmpty)   // plain disk images are fine
    }

    @Test("inside an app's or the system's data is danger")
    func appData() {
        let message = "Inside an app's or the system's data — moving it can break an app"
        #expect(warnings("/Users/test/Library/Application Support/App/blob.bin")
                == [.init(kind: .appData, severity: .danger, message: message)])
        for path in ["/Library/Updates/x.pkg", "/System/Library/x.bin", "/Applications/Big.app/Contents/x",
                     "/usr/local/lib/x.a", "/opt/homebrew/Cellar/x.tar", "/private/var/vm/sleepimage",
                     "/var/log/x.log", "/etc/x.conf", "/bin/x", "/sbin/x"] {
            #expect(kinds(path) == [.appData], "\(path)")
        }
    }

    @Test("iCloud Drive and cloud-storage folders are cloud-synced caution, not app data")
    func cloudSynced() {
        let message = "Synced to the cloud — removing it removes it from your other devices too"
        #expect(warnings("/Users/test/Library/Mobile Documents/com~apple~CloudDocs/big.mov")
                == [.init(kind: .cloudSynced, severity: .caution, message: message)])
        #expect(kinds("/Users/test/Library/CloudStorage/Dropbox/archive.zip") == [.cloudSynced])
        #expect(kinds("/Users/test/Downloads/synced.zip", ubiquitous: true) == [.cloudSynced])
    }

    @Test("project dependencies are caution")
    func projectDependency() {
        for folder in ["node_modules", "Pods", "Carthage", "venv", ".venv", "vendor", "bower_components", "DerivedData"] {
            let found = warnings("/Users/test/dev/app/\(folder)/pkg/big.bin")
            #expect(found.map(\.kind) == [.projectDependency], "\(folder)")
            #expect(found.first?.severity == .caution)
            #expect(found.first?.message.contains(folder) == true)
        }
        #expect(kinds("/Users/test/dev/app/build/big.bin").isEmpty)
    }

    @Test("VM disks, databases and credentials are danger")
    func dangerousTypes() {
        for name in ["disk.vmdk", "disk.vdi", "disk.qcow2", "disk.vhd", "disk.vhdx", "disk.hdd", "big.sparseimage"] {
            #expect(kinds("/Users/test/VMs/\(name)") == [.diskImage], "\(name)")
        }
        for name in ["app.sqlite", "app.sqlite3", "app.sqlitedb", "store.db", "default.realm",
                     "legacy.mdb", "legacy.accdb", "catalog.fmp12"] {
            #expect(kinds("/Users/test/Data/\(name)") == [.database], "\(name)")
        }
        for name in ["cert.p12", "cert.pfx", "vault.kdbx", "login.keychain-db", "id_rsa", "id_ed25519", "wallet.dat", "work.ovpn", "Login Data"] {
            #expect(kinds("/Users/test/Keys/\(name)") == [.credentials], "\(name)")
        }
    }

    @Test("modified within 7 days is caution")
    func recentlyModified() {
        #expect(warnings("/Users/test/Downloads/new.zip", modifiedDaysAgo: 2)
                == [.init(kind: .inUse, severity: .caution, message: "Modified 2 days ago — may still be in use")])
        #expect(kinds("/Users/test/Downloads/old.zip", modifiedDaysAgo: 8).isEmpty)
        #expect(RiskAssessor.assessUserFile(at: URL(fileURLWithPath: "/Users/test/x.zip"), modified: nil,
                                            isUbiquitous: false, now: now, locations: locations).isEmpty)
    }

    @Test("warnings accumulate danger first")
    func ordering() {
        let found = warnings("/Users/test/Library/Containers/app/Data/node_modules/x/store.sqlite", modifiedDaysAgo: 1)
        #expect(found.map(\.kind) == [.appData, .database, .projectDependency, .inUse])
    }

    // MARK: Module wiring (sandbox)

    @Test("the scan attaches warnings using the context's clock; everything stays opt-in → Trash")
    func scanAttachesWarnings() async {
        let box = TempSandbox()
        let home = box.makeDir("home")
        box.makeFile("home/VMs/linux.qcow2", bytes: 20_000)
        box.makeFile("home/Downloads/movie.bin", bytes: 30_000)
        let old = wholeSeconds(Date() - 60 * day)
        box.setDates("home/Downloads/movie.bin", accessed: old, modified: old)

        let module = LargeOldFilesModule(searchRoot: home, minBytes: 10_000, olderThanDays: nil, maxResults: 300,
                                         blockedPaths: [],
                                         locations: .init(home: home, systemDataRoots: []))
        let result = await module.scan(context: ScanContext()) { _ in }
        let byName = Dictionary(uniqueKeysWithValues: result.items.map { ($0.displayName, $0) })

        #expect(byName["linux.qcow2"]?.warnings.map(\.kind) == [.diskImage, .inUse])
        #expect(byName["movie.bin"]?.warnings.isEmpty == true)
        #expect(result.items.allSatisfy { $0.removalMode == .trash && !$0.defaultSelected })
        #expect(result.items.map(\.displayName) == ["movie.bin", "linux.qcow2"])   // largest first

        // A week later the new VM disk is no longer "recently modified".
        let later = await module.scan(context: ScanContext(now: Date() + 8 * day)) { _ in }
        #expect(later.items.first { $0.displayName == "linux.qcow2" }?.warnings.map(\.kind) == [.diskImage])
    }

    @Test("the age filter uses the context's clock")
    func ageFilterUsesContextClock() async {
        let box = TempSandbox()
        let folder = box.makeDir("Downloads")
        box.makeFile("Downloads/big.zip", bytes: 20_000)
        let tenDaysAgo = wholeSeconds(Date() - 10 * day)
        box.setDates("Downloads/big.zip", accessed: tenDaysAgo, modified: tenDaysAgo)
        let module = LargeOldFilesModule(searchRoot: folder, minBytes: 10_000, olderThanDays: 30)

        let today = await module.scan(context: ScanContext()) { _ in }
        #expect(today.items.isEmpty)
        let inAMonth = await module.scan(context: ScanContext(now: Date() + 25 * day)) { _ in }
        #expect(inAMonth.items.count == 1)
    }

    @Test("protected paths are never offered and never cleaned")
    func protectedPathsBlockScanAndClean() async {
        let box = TempSandbox()
        let home = box.makeDir("home")
        let keychain = box.makeFile("home/Library/Keychains/login.keychain-db", bytes: 20_000)
        let zip = box.makeFile("home/Downloads/big.zip", bytes: 20_000)
        let module = LargeOldFilesModule(searchRoot: home, minBytes: 10_000, olderThanDays: nil, maxResults: 300,
                                         blockedPaths: [box.url("home/Library/Keychains")],
                                         locations: .init(home: home, systemDataRoots: []))

        let result = await module.scan(context: ScanContext()) { _ in }
        #expect(result.items.map(\.displayName) == ["big.zip"])

        let cleaningGuard = module.cleaningGuard()
        #expect(cleaningGuard.validate(keychain) == .rejected(.denylisted))
        #expect(cleaningGuard.validate(zip).isAllowed)

        // Even a hand-made item for the blocked file is refused by the Cleaner.
        let spy = SpyRemover()
        let outcome = Cleaner(safetyGuard: cleaningGuard, remover: spy).clean([
            CleanupItem(url: keychain, sizeBytes: 20_000, categoryID: LargeOldFilesModule.files.id,
                        moduleID: module.id, removalMode: .trash),
        ], dryRun: false)
        #expect(spy.trashed.isEmpty && spy.removed.isEmpty)
        #expect(outcome.failures.count == 1)

        // A search that starts inside a protected path finds nothing at all.
        let inside = LargeOldFilesModule(searchRoot: box.url("home/Library/Keychains"), minBytes: 1,
                                         olderThanDays: nil, maxResults: 300,
                                         blockedPaths: [box.url("home/Library/Keychains")],
                                         locations: .init(home: home, systemDataRoots: []))
        let insideResult = await inside.scan(context: ScanContext()) { _ in }
        #expect(insideResult.items.isEmpty)
    }

    @Test("the real protected list covers keychains and the system, for both scan and clean")
    func realProtectedPaths() {
        let paths = Set(LargeOldFilesModule.protectedPaths.map(\.path))
        let home = SystemPaths.home.path
        #expect(paths == [home + "/Library/Keychains", "/Library/Keychains", "/System", "/usr", "/bin", "/sbin",
                          "/private/etc", "/private/var/db"])

        // Validation only — nothing is touched.
        let wholeDisk = LargeOldFilesModule(searchRoot: URL(fileURLWithPath: "/")).cleaningGuard()
        #expect(wholeDisk.validate(URL(fileURLWithPath: "/usr/bin/true")) == .rejected(.denylisted))
        #expect(wholeDisk.validate(URL(fileURLWithPath: "/System/Library/CoreServices/SystemVersion.plist")) == .rejected(.denylisted))
        #expect(wholeDisk.validate(URL(fileURLWithPath: "/etc/hosts")) == .rejected(.denylisted))
        #expect(wholeDisk.validate(SystemPaths.home.appendingPathComponent("Library/Keychains/x.keychain-db"))
                == .rejected(.denylisted))
    }
}
