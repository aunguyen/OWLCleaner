import Foundation

/// Finds large (and optionally old) files under a user-chosen folder. Unlike the
/// cache modules this never auto-selects anything and moves selections to the
/// Trash (recoverable) rather than deleting them — these are the user's own files.
public struct LargeOldFilesModule: CleanupModule {
    public let id = "largeold"
    public let title = "Large & Old Files"
    public let systemImage = "doc.text.magnifyingglass"

    public static let files = CleanupCategory(id: "largeold.files", title: "Large & Old Files", systemImage: "doc")
    public var categories: [CleanupCategory] { [Self.files] }

    /// Never offered and never trashed, wherever the search starts: keychains,
    /// the sealed system, Unix system binaries, system configuration and
    /// databases. The denylist for both the scan and `cleaningGuard()`.
    public static let protectedPaths: [URL] = {
        let home = SystemPaths.home
        return [home.appendingPathComponent("Library/Keychains")] + [
            "/Library/Keychains", "/System", "/usr", "/bin", "/sbin", "/private/etc", "/private/var/db",
        ].map { URL(fileURLWithPath: $0) }
    }()

    public let searchRoot: URL?
    public let minBytes: Int64
    public let olderThanDays: Int?
    public let maxResults: Int

    /// The hard-block denylist in effect (`protectedPaths` outside tests).
    let blockedPaths: [URL]
    /// Where home / system data live, for the location rules.
    let locations: RiskAssessor.UserFileLocations

    public var safeRoots: [URL] { searchRoot.map { [$0] } ?? [] }

    public init(searchRoot: URL? = nil, minBytes: Int64 = 100 * 1024 * 1024,
                olderThanDays: Int? = nil, maxResults: Int = 300) {
        self.init(searchRoot: searchRoot, minBytes: minBytes, olderThanDays: olderThanDays,
                  maxResults: maxResults, blockedPaths: Self.protectedPaths, locations: .standard)
    }

    /// Injectable locations for tests.
    init(searchRoot: URL?, minBytes: Int64, olderThanDays: Int?, maxResults: Int,
         blockedPaths: [URL], locations: RiskAssessor.UserFileLocations) {
        self.searchRoot = searchRoot
        self.minBytes = minBytes
        self.olderThanDays = olderThanDays
        self.maxResults = maxResults
        self.blockedPaths = blockedPaths
        self.locations = locations
    }

    /// Trash-only within the chosen folder. Instead of the cache denylist it
    /// uses `protectedPaths`: these are user files moved recoverably to the
    /// Trash on explicit opt-in, but keychains and system files never move.
    public func cleaningGuard() -> SafetyGuard {
        SafetyGuard(safeRoots: safeRoots, denylist: blockedPaths)
    }

    public func scan(context: ScanContext, progress: @Sendable @escaping (Double) -> Void) async -> ModuleScanResult {
        guard let root = searchRoot, !isInsideProtectedPath(root) else {
            progress(1)
            return ModuleScanResult(moduleID: id, items: [])
        }

        let safetyGuard = SafetyGuard(safeRoots: [root], denylist: blockedPaths)
        // Literal and resolved forms, to avoid even walking into a protected tree.
        let blockedDirectories = Set(blockedPaths.flatMap { url in
            [url.path, SafetyGuard.realPath(url)].compactMap { $0 }
        })
        let keys: Set<URLResourceKey> = [
            .isRegularFileKey, .isSymbolicLinkKey, .isDirectoryKey,
            .totalFileAllocatedSizeKey, .fileAllocatedSizeKey, .fileSizeKey,
            .contentModificationDateKey, .isUbiquitousItemKey,
        ]
        let cutoff = olderThanDays.map { context.now.addingTimeInterval(-Double($0) * 86_400) }

        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, _ in true }
        ) else {
            progress(1)
            return ModuleScanResult(moduleID: id, items: [])
        }

        var items: [CleanupItem] = []
        while let object = enumerator.nextObject() {
            guard let url = object as? URL else { continue }
            guard let values = try? url.resourceValues(forKeys: keys) else { continue }
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if values.isDirectory == true {
                if blockedDirectories.contains(url.path) { enumerator.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true else { continue }

            let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? values.fileSize ?? 0)
            guard size >= minBytes else { continue }
            if let cutoff, let modified = values.contentModificationDate, modified > cutoff { continue }

            guard case let .allowed(canonical) = safetyGuard.validate(url),
                  FileManager.default.isDeletableFile(atPath: canonical.path) else { continue }

            let warnings = RiskAssessor.assessUserFile(
                at: canonical,
                modified: values.contentModificationDate,
                isUbiquitous: values.isUbiquitousItem == true,
                now: context.now,
                locations: locations
            )
            items.append(CleanupItem(
                url: canonical,
                displayName: url.lastPathComponent,
                sizeBytes: size,
                categoryID: Self.files.id,
                moduleID: id,
                removalMode: .trash,
                defaultSelected: false,
                note: "→ Trash",
                warnings: warnings
            ))
        }

        // Largest first (path as a stable tie-break), capped to keep the list reviewable.
        items.sort { lhs, rhs in
            lhs.sizeBytes != rhs.sizeBytes ? lhs.sizeBytes > rhs.sizeBytes : lhs.url.path < rhs.url.path
        }
        if items.count > maxResults { items = Array(items.prefix(maxResults)) }
        progress(1)
        return ModuleScanResult(moduleID: id, items: items)
    }

    /// Re-assess one found file just before it is trashed (it may have been
    /// modified, or synced to the cloud, since the scan). Nil if it is gone, no
    /// longer a regular file, or now outside the folder / inside a protected path.
    public func reassess(_ item: CleanupItem, context: ScanContext) -> CleanupItem? {
        guard let root = searchRoot,
              SafetyGuard(safeRoots: [root], denylist: blockedPaths).validate(item.url).isAllowed
        else { return nil }
        var url = item.url
        url.removeAllCachedResourceValues()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey,
                                         .contentModificationDateKey, .isUbiquitousItemKey]
        guard let values = try? url.resourceValues(forKeys: keys),
              values.isRegularFile == true, values.isSymbolicLink != true else { return nil }
        let warnings = RiskAssessor.assessUserFile(
            at: item.url,
            modified: values.contentModificationDate,
            isUbiquitous: values.isUbiquitousItem == true,
            now: context.now,
            locations: locations
        )
        return CleanupItem(url: item.url, displayName: item.displayName, sizeBytes: item.sizeBytes,
                           categoryID: item.categoryID, moduleID: id, removalMode: .trash,
                           defaultSelected: false, note: item.note, warnings: warnings)
    }

    /// A search started at or inside a protected path finds nothing (and does
    /// not walk it at all).
    private func isInsideProtectedPath(_ url: URL) -> Bool {
        let candidate = SafetyGuard.resolvedComponents(url)
        return blockedPaths.map(SafetyGuard.resolvedComponents).contains { blocked in
            candidate == blocked || SafetyGuard.componentsContain(blocked, candidate: candidate)
        }
    }
}
