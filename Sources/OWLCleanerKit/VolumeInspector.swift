import Foundation

/// How full a volume is, for colouring the capacity gauges.
public enum CapacityLevel: String, Sendable, Hashable, Codable {
    case normal
    /// Getting full (≥ 80% used).
    case low
    /// Nearly full (≥ 90% used): macOS starts to struggle.
    case critical

    public static func forUsedFraction(_ fraction: Double) -> CapacityLevel {
        switch fraction {
        case 0.90...: return .critical
        case 0.80...: return .low
        default: return .normal
        }
    }
}

/// Capacity snapshot of one mounted volume ("hard drive").
public struct VolumeInfo: Sendable, Identifiable, Hashable {
    /// Stable identity: the volume UUID when known, else the mount path.
    public let id: String
    /// Where the volume is mounted (`/` for the startup disk).
    public let url: URL
    public let name: String
    public let totalBytes: Int64
    /// What Finder calls "available": free space plus purgeable space macOS
    /// will release on demand.
    public let availableBytes: Int64
    /// Strictly free space (no purgeable).
    public let freeBytes: Int64
    public let isStartup: Bool
    public let isInternal: Bool
    public let isEjectable: Bool
    public let isReadOnly: Bool

    public init(id: String, url: URL, name: String, totalBytes: Int64, availableBytes: Int64,
                freeBytes: Int64, isStartup: Bool, isInternal: Bool, isEjectable: Bool,
                isReadOnly: Bool = false) {
        self.id = id
        self.url = url
        self.name = name
        self.totalBytes = max(totalBytes, 0)
        self.availableBytes = min(max(availableBytes, 0), max(totalBytes, 0))
        self.freeBytes = min(max(freeBytes, 0), max(totalBytes, 0))
        self.isStartup = isStartup
        self.isInternal = isInternal
        self.isEjectable = isEjectable
        self.isReadOnly = isReadOnly
    }

    public var usedBytes: Int64 { max(totalBytes - availableBytes, 0) }

    /// Purgeable space (counted as available, released by macOS when needed).
    public var purgeableBytes: Int64 { max(availableBytes - freeBytes, 0) }

    /// Fraction of the volume in use, 0…1.
    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(max(Double(usedBytes) / Double(totalBytes), 0), 1)
    }

    public var level: CapacityLevel { .forUsedFraction(usedFraction) }

    /// Used fraction if `bytes` more were freed (clamped to 0…1). An estimate:
    /// APFS snapshots or still-open files can keep some of it allocated.
    public func usedFraction(afterFreeing bytes: Int64) -> Double {
        guard totalBytes > 0 else { return 0 }
        let used = max(usedBytes - max(bytes, 0), 0)
        return min(Double(used) / Double(totalBytes), 1)
    }
}

/// Reads capacity for the startup disk and other mounted local volumes.
public enum VolumeInspector {

    private static let keys: Set<URLResourceKey> = [
        .volumeNameKey, .volumeLocalizedNameKey, .volumeUUIDStringKey,
        .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeAvailableCapacityForImportantUsageKey,
        .volumeIsInternalKey, .volumeIsEjectableKey, .volumeIsRootFileSystemKey,
        .volumeIsBrowsableKey, .volumeIsLocalKey, .volumeIsReadOnlyKey,
    ]

    /// The startup disk first, then other local, browsable volumes by name.
    ///
    /// APFS traps handled here: the startup disk's numbers come from the home
    /// directory's volume (the writable Data volume shares the container with
    /// the sealed system volume at `/`); hidden system volumes are skipped;
    /// simulator runtime volumes are skipped; duplicates are dropped by UUID.
    public static func mountedVolumes() -> [VolumeInfo] {
        var result: [VolumeInfo] = []
        var seen = Set<String>()

        // The writable Data volume (where `~` normally lives) shares the startup
        // container with the sealed system volume at `/` and reports its real
        // numbers. If the home folder lives on some other volume, use `/` itself.
        let root = URL(fileURLWithPath: "/")
        let home = FileManager.default.homeDirectoryForCurrentUser
        let homeVolume = (try? home.resourceValues(forKeys: [.volumeURLKey]))?.volume?.path
        let source = (homeVolume == "/" || homeVolume == "/System/Volumes/Data") ? home : root
        if let startup = info(for: root, valuesFrom: source, isStartup: true) {
            result.append(startup)
            seen.insert(startup.id)
        }

        let mounted = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys),
            options: [.skipHiddenVolumes]
        ) ?? []

        var others: [VolumeInfo] = []
        for url in mounted where url.path != "/" {
            guard !url.path.hasPrefix("/Library/Developer/CoreSimulator"),
                  !url.path.hasPrefix("/System/Volumes"),
                  let values = try? url.resourceValues(forKeys: keys),
                  values.volumeIsLocal != false,
                  values.volumeIsBrowsable != false,
                  let volume = info(for: url, values: values, isStartup: false),
                  volume.totalBytes > 0,
                  !seen.contains(volume.id)
            else { continue }
            seen.insert(volume.id)
            others.append(volume)
        }
        others.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return result + others
    }

    /// The volume `url` lives on: the deepest mount point containing it, or the
    /// startup disk for anything not under another mount (e.g. `~`, `/var`).
    public static func volume(containing url: URL, in volumes: [VolumeInfo]) -> VolumeInfo? {
        let path = url.standardizedFileURL.pathComponents
        let candidates = volumes.filter { !$0.isStartup }.filter { volume in
            let mount = volume.url.standardizedFileURL.pathComponents
            return path.count >= mount.count && Array(path.prefix(mount.count)) == mount
        }
        if let deepest = candidates.max(by: { $0.url.pathComponents.count < $1.url.pathComponents.count }) {
            return deepest
        }
        return volumes.first(where: \.isStartup)
    }

    // MARK: - Building

    private static func info(for mount: URL, valuesFrom source: URL, isStartup: Bool) -> VolumeInfo? {
        guard let values = try? source.resourceValues(forKeys: keys) else { return nil }
        // Name the startup disk after `/` ("Macintosh HD"), not the Data volume.
        let rootName = (try? mount.resourceValues(forKeys: [.volumeLocalizedNameKey]))?.volumeLocalizedName
        return info(for: mount, values: values, isStartup: isStartup, nameOverride: rootName)
    }

    private static func info(for mount: URL, values: URLResourceValues, isStartup: Bool,
                             nameOverride: String? = nil) -> VolumeInfo? {
        guard let total = values.volumeTotalCapacity else { return nil }
        let free = Int64(values.volumeAvailableCapacity ?? 0)
        // "Important usage" includes purgeable space (what Finder shows). It is
        // 0/absent on read-only volumes such as mounted disk images; fall back.
        let important = values.volumeAvailableCapacityForImportantUsage ?? 0
        let available = important > 0 ? important : free
        let name = nameOverride ?? values.volumeLocalizedName ?? values.volumeName ?? mount.lastPathComponent
        return VolumeInfo(
            id: values.volumeUUIDString ?? mount.path,
            url: mount,
            name: name,
            totalBytes: Int64(total),
            availableBytes: available,
            freeBytes: free,
            isStartup: isStartup,
            isInternal: values.volumeIsInternal ?? false,
            isEjectable: values.volumeIsEjectable ?? false,
            isReadOnly: isStartup ? false : (values.volumeIsReadOnly ?? false)
        )
    }
}
