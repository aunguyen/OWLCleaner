import Foundation

/// What one walk of a top-level item learned about it.
///
/// Built only from file-system metadata (names, types, sizes, dates). File
/// contents are never read. The `RiskAssessor` turns a profile into warnings.
public struct ItemProfile: Sendable, Equatable {

    /// Kinds of content worth warning about, recognised by name / extension only.
    public enum FindingKind: String, Sendable, Hashable, CaseIterable {
        /// Documents, creative files, patches, git bundles, raw photos, projects…
        case userContent
        /// Keychains, key files, password vaults, wallets.
        case credentials
        /// Virtual-machine disks and sparse images (not plain `.dmg` / `.iso`).
        case diskImage
        /// An in-progress document save (`TemporaryItems`, "(A Document Being Saved By…").
        case unsavedWork
        /// A *descendant* directory named `backup` / `backups`.
        case backupFolder
        /// Documents, keys or backup folders inside a package-manager tree
        /// (`checkouts`, `node_modules`, `Pods`…): usually third-party files that
        /// ship with a dependency, but not certainly — so a caution, not silence.
        case dependencyContent
    }

    /// How many matches of one kind, with one example for the message.
    public struct Finding: Sendable, Equatable {
        public var count: Int
        /// Path relative to the item (the item's own name when the item itself
        /// matched). The shallowest match wins, ties broken alphabetically, so
        /// the example is deterministic and the easiest one to find.
        public var example: String

        public init(count: Int, example: String) {
            self.count = count
            self.example = example
        }
    }

    public var url: URL
    public var isDirectory: Bool
    /// Allocated bytes: regular files only, symlinks never followed (counted 0).
    public var allocatedBytes: Int64
    /// Newest of: modification date of the item and every descendant (files and
    /// directories) and access date of regular files. Directory access dates are
    /// ignored (listing a directory updates them).
    public var lastUsed: Date?
    /// When the top-level item was added to its parent (e.g. moved to the Trash).
    public var addedToDirectoryDate: Date?
    /// Sockets, named pipes and device nodes at or below the item.
    public var specialFileCount: Int
    public var findings: [FindingKind: Finding]

    public init(
        url: URL,
        isDirectory: Bool = false,
        allocatedBytes: Int64 = 0,
        lastUsed: Date? = nil,
        addedToDirectoryDate: Date? = nil,
        specialFileCount: Int = 0,
        findings: [FindingKind: Finding] = [:]
    ) {
        self.url = url
        self.isDirectory = isDirectory
        self.allocatedBytes = allocatedBytes
        self.lastUsed = lastUsed
        self.addedToDirectoryDate = addedToDirectoryDate
        self.specialFileCount = specialFileCount
        self.findings = findings
    }

    public var name: String { url.lastPathComponent }
}

/// Walks a top-level item once, collecting everything the risk rules need.
public enum ItemProfiler {

    static let keys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey, .fileResourceTypeKey,
        .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
        .contentModificationDateKey, .contentAccessDateKey,
    ]
    private static let topLevelKeys: Set<URLResourceKey> = keys.union([.addedToDirectoryDateKey])

    /// Profile `url` in a single directory walk.
    ///
    /// - Parameter inspectsContents: when false, names are not classified
    ///   (no findings); sizes, dates and special files are still collected.
    public static func profile(of url: URL, inspectsContents: Bool = true) -> ItemProfile {
        var profile = ItemProfile(url: url)
        var fresh = url
        fresh.removeAllCachedResourceValues()   // a reused URL must not report stale dates
        guard let values = try? fresh.resourceValues(forKeys: topLevelKeys) else { return profile }
        profile.addedToDirectoryDate = values.addedToDirectoryDate
        if values.isSymbolicLink == true { return profile }   // counted 0, never followed

        var collector = Collector(inspectsContents: inspectsContents)
        collector.visit(values, url: url, level: 0)

        if values.isDirectory == true {
            profile.isDirectory = true
            if let enumerator = FileManager.default.enumerator(
                at: url,
                includingPropertiesForKeys: Array(keys),
                options: [],
                errorHandler: { _, _ in true }   // skip unreadable entries, keep going
            ) {
                for case let entry as URL in enumerator {
                    guard let entryValues = try? entry.resourceValues(forKeys: keys) else { continue }
                    if entryValues.isSymbolicLink == true {
                        enumerator.skipDescendants()   // never follow a symlinked directory
                        continue
                    }
                    collector.visit(entryValues, url: entry, level: enumerator.level)
                }
            }
            profile.allocatedBytes = collector.bytes
        } else {
            // A top-level file (or special file) counts its own allocation.
            profile.allocatedBytes = fileBytes(values)
        }

        profile.lastUsed = collector.lastUsed
        profile.specialFileCount = collector.specialFiles
        profile.findings = collector.findings
        return profile
    }

    static func fileBytes(_ values: URLResourceValues) -> Int64 {
        Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
    }

    private static let specialTypes: Set<URLFileResourceType> = [
        .socket, .namedPipe, .characterSpecial, .blockSpecial,
    ]

    /// Mutable state for one walk.
    private struct Collector {
        let inspectsContents: Bool
        var bytes: Int64 = 0
        var lastUsed: Date?
        var specialFiles = 0
        var findings: [ItemProfile.FindingKind: ItemProfile.Finding] = [:]
        private var exampleDepth: [ItemProfile.FindingKind: Int] = [:]
        /// Open package directories, innermost last: inside a counted package the
        /// same kind is not counted again (a `.pages` bundle's preview PDF, a
        /// `.utm`'s qcow2); inside a code bundle nothing is user content.
        private var suppressed: [(level: Int, kind: ItemProfile.FindingKind)] = []
        /// Level of the outermost open package-manager tree, if inside one.
        private var dependencyLevel: Int?
        /// An open `TemporaryItems` folder not yet known to hold anything. It only
        /// counts as an in-progress save once something is found inside it (macOS
        /// leaves empty ones behind in many daemons' temp folders).
        private var openTemporaryItems: (level: Int, url: URL)?

        init(inspectsContents: Bool) {
            self.inspectsContents = inspectsContents
        }

        mutating func visit(_ values: URLResourceValues, url: URL, level: Int) {
            let isRegular = values.isRegularFile == true
            let isDirectory = values.isDirectory == true

            // Size: regular descendants only (the top level is sized by the caller).
            if level > 0, isRegular { bytes += ItemProfiler.fileBytes(values) }

            // Activity.
            note(values.contentModificationDate)
            if isRegular { note(values.contentAccessDate) }

            if let type = values.fileResourceType, ItemProfiler.specialTypes.contains(type) {
                specialFiles += 1
            }

            guard inspectsContents else { return }
            // Pre-order walk: an entry at `level` closes every folder opened at
            // the same or a deeper level (they were earlier siblings' subtrees).
            while let last = suppressed.last, last.level >= level { suppressed.removeLast() }
            if let open = dependencyLevel, level <= open { dependencyLevel = nil }
            if let open = openTemporaryItems, level <= open.level { openTemporaryItems = nil }

            if let open = openTemporaryItems {   // something inside a TemporaryItems folder
                record(.unsavedWork, url: open.url, level: open.level)
                openTemporaryItems = nil          // count each folder once
            }

            let name = url.lastPathComponent
            for match in FileClassifier.findings(name: name, isDirectory: isDirectory,
                                                 isRegularFile: isRegular, isTopLevel: level == 0)
            where !suppressed.contains(where: { $0.kind == match }) {
                if match == .unsavedWork, isDirectory, name.lowercased() == "temporaryitems" {
                    openTemporaryItems = (level, url)   // decided by what is inside
                    continue
                }
                if dependencyLevel != nil, FileClassifier.thirdPartyKinds.contains(match) {
                    record(.dependencyContent, url: url, level: level)
                } else {
                    record(match, url: url, level: level)
                }
                if isDirectory, FileClassifier.packageKinds.contains(match) {
                    suppressed.append((level, match))
                }
            }
            // Everything inside an app / framework / code bundle ships with the
            // software (resource PDFs, a bundle's own executable named `x.bundle`),
            // so it is never the user's content.
            if isDirectory, FileClassifier.isCodeBundle(name: name) {
                suppressed.append((level, .userContent))
            }
            // Package-manager trees usually hold third-party source: SwiftPM
            // checkouts ship .patch / .docx files, npm packages ship test keys.
            // Matches inside them are reported as `dependencyContent` (a caution)
            // instead of the user's own content. Sockets, in-progress saves and
            // disk images inside them still count as themselves.
            if isDirectory, level > 0, dependencyLevel == nil,
               FileClassifier.dependencyDirectoryNames.contains(name) {
                dependencyLevel = level
            }
        }

        private mutating func note(_ date: Date?) {
            guard let date else { return }
            if let current = lastUsed, current >= date { return }
            lastUsed = date
        }

        private mutating func record(_ kind: ItemProfile.FindingKind, url: URL, level: Int) {
            let relative = level == 0
                ? url.lastPathComponent
                : url.pathComponents.suffix(level).joined(separator: "/")
            guard var finding = findings[kind], let depth = exampleDepth[kind] else {
                findings[kind] = ItemProfile.Finding(count: 1, example: relative)
                exampleDepth[kind] = level
                return
            }
            finding.count += 1
            if level < depth || (level == depth && relative < finding.example) {
                finding.example = relative
                exampleDepth[kind] = level
            }
            findings[kind] = finding
        }
    }
}

/// Name / extension vocabularies shared by the scanner and the Large & Old rules.
enum FileClassifier {

    /// User-content formats that are single files (a *directory* with one of
    /// these extensions, e.g. a cached `web.claude.ai` folder, is not one).
    static let userContentFileExtensions: Set<String> = [
        // documents
        "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "rtf", "odt", "ods", "odp",
        // creative
        "psd", "ai", "indd", "fig", "xd", "afdesign", "afphoto", "afpub", "procreate",
        // work products (a regular-file `.bundle` is a git bundle — see `findings`)
        "patch", "diff",
        // raw photos and video
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "mov",
    ]
    /// User-content formats saved either as a single file or as a package directory.
    static let userContentFileOrPackageExtensions: Set<String> = ["pages", "numbers", "key", "sketch"]
    /// User-content formats that are always package directories.
    static let userContentPackageExtensions: Set<String> = [
        "rtfd", "xcarchive", "fcpbundle", "logicx", "band", "photoslibrary",
    ]

    /// Code packages: their insides ship with the software, never user content.
    static let codeBundleExtensions: Set<String> = [
        "app", "bundle", "framework", "appex", "xpc", "plugin", "kext", "xctest", "dsym",
    ]

    /// Directories whose contents are third-party dependencies fetched by a
    /// package manager (exact names).
    static let dependencyDirectoryNames: Set<String> = [
        "SourcePackages", "checkouts", "node_modules", "Pods", "Carthage",
        "site-packages", "bower_components", "vendor",
    ]

    /// Finding kinds that, inside a dependency tree, are reported as `dependencyContent`.
    static let thirdPartyKinds: Set<ItemProfile.FindingKind> = [.userContent, .credentials, .backupFolder]

    static func isCodeBundle(name: String) -> Bool {
        codeBundleExtensions.contains(pathExtension(of: name))
    }

    static let credentialExtensions: Set<String> = [
        "keychain", "keychain-db", "p12", "pfx", "kdbx", "opvault", "agilekeychain", "1pif", "ovpn",
    ]
    /// Lowercased file names. Beyond the SSH keys and wallets: browser
    /// saved-password stores (Chromium `Login Data`, Firefox `logins.json` /
    /// `key4.db`), which embedded web views and automation profiles keep in caches.
    static let credentialNames: Set<String> = [
        "id_rsa", "id_ed25519", "id_ecdsa", "wallet.dat",
        "login data", "logins.json", "key4.db",
    ]

    /// VM disks and sparse images only: plain `dmg` / `iso` / `img` are ordinary
    /// downloads (e.g. the Homebrew cache) and are deliberately absent.
    static let diskImageExtensions: Set<String> = [
        "vmdk", "vdi", "qcow2", "vhd", "vhdx", "hdd", "sparseimage", "sparsebundle",
        "utm", "vmwarevm", "pvm",
    ]

    static let databaseExtensions: Set<String> = [
        "sqlite", "sqlite3", "sqlitedb", "db", "realm", "mdb", "accdb", "fmp12",
    ]

    /// Kinds whose matching *directories* are packages: their insides are not
    /// counted again for the same kind.
    static let packageKinds: Set<ItemProfile.FindingKind> = [.userContent, .diskImage, .credentials]

    static func pathExtension(of name: String) -> String {
        (name as NSString).pathExtension.lowercased()
    }

    static func isCredential(name: String) -> Bool {
        credentialExtensions.contains(pathExtension(of: name)) || credentialNames.contains(name.lowercased())
    }

    /// Content findings for one entry, in a fixed order.
    static func findings(name: String, isDirectory: Bool, isRegularFile: Bool,
                         isTopLevel: Bool) -> [ItemProfile.FindingKind] {
        let lower = name.lowercased()
        let ext = pathExtension(of: name)
        var result: [ItemProfile.FindingKind] = []

        let isUserContent: Bool
        if isRegularFile {
            isUserContent = userContentFileExtensions.contains(ext)
                || userContentFileOrPackageExtensions.contains(ext)
                || ext == "bundle"                    // git bundle; a .bundle *directory* is code
        } else if isDirectory {
            isUserContent = userContentFileOrPackageExtensions.contains(ext)
                || userContentPackageExtensions.contains(ext)
        } else {
            isUserContent = false
        }
        if isUserContent { result.append(.userContent) }
        if isCredential(name: name) { result.append(.credentials) }
        if diskImageExtensions.contains(ext) { result.append(.diskImage) }
        if (isDirectory && lower == "temporaryitems") || lower.contains("(a document being saved by") {
            result.append(.unsavedWork)
        }
        if isDirectory, !isTopLevel, lower == "backup" || lower == "backups" {
            result.append(.backupFolder)
        }
        return result
    }
}
