import Foundation

/// Decides why an item may not be safe to remove.
///
/// Pure and deterministic: everything time- or environment-dependent comes from
/// the `ScanContext` (`now`, running apps) and the profile. Warnings are ordered
/// danger first, then caution, each in rule order. Any warning makes the item
/// opt-in; a danger warning also makes the scanner move it to the Trash.
public enum RiskAssessor {

    public typealias RootPolicy = DirectoryJunkScanner.RootPolicy

    // MARK: - Cache / temp / trash items (DirectoryJunkScanner)

    public static func assess(_ profile: ItemProfile, categoryID: String, policy: RootPolicy,
                              context: ScanContext) -> [ItemWarning] {
        let name = profile.name
        let lower = name.lowercased()
        var danger: [ItemWarning] = []
        var caution: [ItemWarning] = []

        // Content rules (skipped where the user already chose to throw things away).
        if policy.inspectsContents {
            if let found = profile.findings[.userContent] {
                danger.append(.init(kind: .userContent, severity: .danger,
                                    message: "Contains your files (\(plural(found.count, "document")), e.g. \(found.example))"))
            }
            if let found = profile.findings[.credentials] {
                danger.append(.init(kind: .credentials, severity: .danger,
                                    message: "Contains keys or credentials (e.g. \(found.example))"))
            }
            if let found = profile.findings[.diskImage] {
                danger.append(.init(kind: .diskImage, severity: .danger,
                                    message: "Contains a virtual-machine or disk image (e.g. \(found.example))"))
            }
            if profile.specialFileCount > 0 {
                let count = profile.specialFileCount
                danger.append(.init(kind: .liveConnection, severity: .danger,
                                    message: "A running process is connected through it (\(count) \(count == 1 ? "socket/pipe" : "sockets/pipes"))"))
            }
            if profile.findings[.unsavedWork] != nil {
                danger.append(.init(kind: .unsavedWork, severity: .danger,
                                    message: "Holds an in-progress document save"))
            }
            if hasSensitiveName(lower) {
                danger.append(.init(kind: .sensitiveName, severity: .danger,
                                    message: "Name suggests important data (\"\(name)\")"))
            } else if let found = profile.findings[.backupFolder] {
                danger.append(.init(kind: .sensitiveName, severity: .danger,
                                    message: "Name suggests important data (\"\(found.example)\")"))
            }
            if let found = profile.findings[.dependencyContent] {
                caution.append(.init(kind: .projectDependency, severity: .caution,
                                     message: "Package checkouts include documents or keys (e.g. \(found.example)) — usually third-party, check first"))
            }
        }

        // Installed payloads, device symbols (always).
        if let note = CautionRules.note(forItemAt: profile.url, categoryID: categoryID) {
            caution.append(.init(kind: .costlyToRegenerate, severity: .caution, message: note))
        }

        // The owning app is running.
        var runningMessages: [String] = []
        if let app = context.runningApps.first(where: { ownsLocation($0, prefixes: policy.ownerBundleIDPrefixes) }) {
            runningMessages.append(runningMessage(app))
        }
        if policy.matchItemsToRunningApps,
           let app = context.runningApps.first(where: { matches(itemNamed: name, app: $0) }) {
            runningMessages.append(runningMessage(app))
        }
        for message in uniqued(runningMessages) {
            caution.append(.init(kind: .appRunning, severity: .caution, message: message))
        }

        // Used recently: something may be using it right now.
        if let window = policy.activityWindow, let lastUsed = profile.lastUsed,
           context.now.timeIntervalSince(lastUsed) <= window {
            caution.append(.init(kind: .inUse, severity: .caution,
                                 message: "Used \(relativeTime(since: lastUsed, now: context.now)) — may be in use"))
        }

        // Only just thrown away. Drives that don't record a date-added (exFAT,
        // FAT, some network shares) can't prove an item is old, so it is flagged
        // rather than silently treated as safe.
        if let window = policy.recentlyAddedWindow {
            if let added = profile.addedToDirectoryDate {
                if context.now.timeIntervalSince(added) <= window {
                    caution.append(.init(kind: .recentlyTrashed, severity: .caution,
                                         message: "Moved to the Trash \(relativeTime(since: added, now: context.now))"))
                }
            } else {
                caution.append(.init(kind: .recentlyTrashed, severity: .caution,
                                     message: "This drive doesn't record when items were trashed — check before deleting"))
            }
        }

        // Managed by macOS.
        if isSensitiveAppleDaemonCache(lower) {
            caution.append(.init(kind: .systemManaged, severity: .caution,
                                 message: "Used by macOS background services (iCloud, downloads…)"))
        } else if policy.isMacOSManaged, lower.hasPrefix("com.apple.") || lower == "mds" {
            caution.append(.init(kind: .systemManaged, severity: .caution,
                                 message: "Managed by macOS — may need a restart to rebuild"))
        }

        if policy.isSharedSystemWide {
            caution.append(.init(kind: .sharedSystemWide, severity: .caution,
                                 message: "System-wide cache shared by all users"))
        }

        return danger + caution
    }

    // MARK: - Large & Old files (per file)

    /// Where a user file lives, for the Large & Old location rules. Injectable
    /// so tests can exercise the rules without real system paths.
    struct UserFileLocations: Sendable {
        /// Literal and symlink-resolved components of the home folder.
        let homeForms: [[String]]
        /// Same, for each root whose contents belong to apps or the system.
        let systemForms: [[String]]

        init(home: URL, systemDataRoots: [URL]) {
            homeForms = RiskAssessor.componentForms(of: home)
            systemForms = systemDataRoots.flatMap(RiskAssessor.componentForms(of:))
        }

        static let systemRootPaths = [
            "/Library", "/System", "/Applications", "/usr", "/opt", "/private", "/var",
            "/etc", "/bin", "/sbin",
        ]

        static var standard: UserFileLocations {
            UserFileLocations(home: SystemPaths.home,
                              systemDataRoots: systemRootPaths.map { URL(fileURLWithPath: $0) })
        }
    }

    /// Warnings for one file found by the Large & Old finder.
    public static func assessUserFile(at url: URL, modified: Date?, isUbiquitous: Bool,
                                      context: ScanContext) -> [ItemWarning] {
        assessUserFile(at: url, modified: modified, isUbiquitous: isUbiquitous,
                       now: context.now, locations: .standard)
    }

    static func assessUserFile(at url: URL, modified: Date?, isUbiquitous: Bool, now: Date,
                               locations: UserFileLocations) -> [ItemWarning] {
        let path = url.pathComponents
        let name = url.lastPathComponent
        let ext = FileClassifier.pathExtension(of: name)
        var danger: [ItemWarning] = []
        var caution: [ItemWarning] = []

        func underHome(_ relative: [String]) -> Bool {
            locations.homeForms.contains { contains($0 + relative, path) }
        }
        let inCloud = underHome(["Library", "Mobile Documents"]) || underHome(["Library", "CloudStorage"])
        let inUserLibrary = underHome(["Library"]) && !inCloud
        let inSystem = locations.systemForms.contains { contains($0, path) }

        if inUserLibrary || inSystem {
            danger.append(.init(kind: .appData, severity: .danger,
                                message: "Inside an app's or the system's data — moving it can break an app"))
        }
        if FileClassifier.diskImageExtensions.contains(ext) {
            danger.append(.init(kind: .diskImage, severity: .danger,
                                message: "A virtual-machine or disk image — it may hold a whole system"))
        }
        if FileClassifier.databaseExtensions.contains(ext) {
            danger.append(.init(kind: .database, severity: .danger,
                                message: "A database file — likely an app's live data"))
        }
        if FileClassifier.isCredential(name: name) {
            danger.append(.init(kind: .credentials, severity: .danger,
                                message: "Looks like keys or credentials"))
        }

        if inCloud || isUbiquitous {
            caution.append(.init(kind: .cloudSynced, severity: .caution,
                                 message: "Synced to the cloud — removing it removes it from your other devices too"))
        }
        if let component = path.first(where: { projectDependencyFolders.contains($0.lowercased()) }) {
            caution.append(.init(kind: .projectDependency, severity: .caution,
                                 message: "Part of a project's dependencies (\(component)) — the project may stop building"))
        }
        if let modified, now.timeIntervalSince(modified) <= 7 * 86_400 {
            caution.append(.init(kind: .inUse, severity: .caution,
                                 message: "Modified \(relativeTime(since: modified, now: now)) — may still be in use"))
        }

        return danger + caution
    }

    // MARK: - Running apps

    /// Whether `app` is one of the apps that own a location (bundle-ID prefix).
    static func ownsLocation(_ app: RunningApp, prefixes: [String]) -> Bool {
        guard let id = app.bundleID?.lowercased(), !id.isEmpty else { return false }
        return prefixes.contains { !$0.isEmpty && id.hasPrefix($0.lowercased()) }
    }

    /// Whether a per-app item (e.g. `~/Library/Caches/<bundle id>`) belongs to `app`.
    /// All comparisons are case-insensitive.
    public static func matches(itemNamed itemName: String, app: RunningApp) -> Bool {
        let item = itemName.lowercased()
        guard !item.isEmpty else { return false }
        if let id = app.bundleID?.lowercased(), !id.isEmpty {
            if item == id || item.hasPrefix(id + ".") { return true }
            // `com.vendor.App` ↔ running `com.vendor.App.helper`; require 3+ parts so
            // a bare `com.apple` never matches every Apple process.
            let parts = item.split(separator: ".", omittingEmptySubsequences: true)
            if parts.count >= 3, id.hasPrefix(item + ".") { return true }
            // Instruments recordings in the temp folder.
            if id == "com.apple.dt.instruments", item.hasPrefix("instruments"), item.hasSuffix(".ktrace") {
                return true
            }
        }
        if let appName = app.name?.lowercased(), !appName.isEmpty, item == appName { return true }
        // Vendor-named folders: `Google` ↔ com.google.Chrome, `BraveSoftware` ↔
        // com.brave.Browser, `Mozilla` ↔ org.mozilla.firefox. Apple is excluded
        // (Finder and Dock always run; Apple caches have their own rules).
        if let vendor = vendor(ofBundleID: app.bundleID), !item.contains(".") {
            let folder = item.hasSuffix("software") ? String(item.dropLast("software".count)) : item
            if folder == vendor { return true }
        }
        return false
    }

    /// The vendor part of a reverse-DNS bundle ID (`com.google.Chrome` → `google`),
    /// or nil when too short to be meaningful or Apple's own.
    static func vendor(ofBundleID bundleID: String?) -> String? {
        guard let parts = bundleID?.lowercased().split(separator: "."), parts.count >= 3 else { return nil }
        let vendor = String(parts[1])
        guard vendor.count >= 3, vendor != "apple" else { return nil }
        return vendor
    }

    private static func runningMessage(_ app: RunningApp) -> String {
        let label = [app.name, app.bundleID].compactMap { $0 }.first { !$0.isEmpty } ?? "An app that uses it"
        return "\(label) is running — quit it first"
    }

    // MARK: - Names

    /// Lowercased substrings of
    /// `backup|keychain|wallet|credential|secret|password|passwd|private[-_ ]?key|ssh|gnupg|vault|mnemonic|seed phrase|recovery[-_ ]?key|licen[cs]e`.
    static let sensitiveNameTerms: [String] = [
        "backup", "keychain", "wallet", "credential", "secret", "password", "passwd",
        "privatekey", "private-key", "private_key", "private key",
        "ssh", "gnupg", "vault", "mnemonic", "seed phrase",
        "recoverykey", "recovery-key", "recovery_key", "recovery key",
        "licence", "license",
    ]

    static func hasSensitiveName(_ lowercasedName: String) -> Bool {
        sensitiveNameTerms.contains { lowercasedName.contains($0) }
    }

    /// Caches Apple's background daemons rely on (iCloud, downloads, Home, Find My…).
    static let sensitiveAppleDaemonCaches: Set<String> = [
        "com.apple.bird", "cloudkit", "com.apple.cloudd", "com.apple.nsurlsessiond",
        "com.apple.appstore", "com.apple.appstoreagent", "com.apple.softwareupdate",
        "com.apple.akd", "com.apple.containermanagerd", "com.apple.homekit", "com.apple.homed",
        "familycircle", "com.apple.passd",
    ]
    static let sensitiveAppleDaemonPrefixes = ["com.apple.findmy", "com.apple.icloud"]

    static func isSensitiveAppleDaemonCache(_ lowercasedName: String) -> Bool {
        sensitiveAppleDaemonCaches.contains(lowercasedName)
            || sensitiveAppleDaemonPrefixes.contains { lowercasedName.hasPrefix($0) }
    }

    static let projectDependencyFolders: Set<String> = [
        "node_modules", "pods", "carthage", "venv", ".venv", "vendor", "bower_components", "deriveddata",
    ]

    // MARK: - Formatting

    /// "just now", "12 minutes ago", "3 hours ago", "2 days ago". Future dates
    /// (clock skew) read as "just now".
    public static func relativeTime(since date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        switch seconds {
        case ..<60: return "just now"
        case ..<3_600: return "\(plural(Int(seconds / 60), "minute")) ago"
        case ..<86_400: return "\(plural(Int(seconds / 3_600), "hour")) ago"
        default: return "\(plural(Int(seconds / 86_400), "day")) ago"
        }
    }

    static func plural(_ count: Int, _ noun: String) -> String {
        "\(count) \(noun)\(count == 1 ? "" : "s")"
    }

    // MARK: - Helpers

    private static func uniqued(_ messages: [String]) -> [String] {
        var seen = Set<String>()
        return messages.filter { seen.insert($0).inserted }
    }

    /// The literal and symlink-resolved component forms of a root.
    static func componentForms(of url: URL) -> [[String]] {
        let literal = url.pathComponents
        let resolved = SafetyGuard.resolvedComponents(url)
        return literal == resolved ? [literal] : [literal, resolved]
    }

    /// True when `path` is strictly inside `root`.
    private static func contains(_ root: [String], _ path: [String]) -> Bool {
        SafetyGuard.componentsContain(root, candidate: path)
    }
}
