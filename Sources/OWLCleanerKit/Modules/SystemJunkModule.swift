import Foundation

/// Reclaims regenerable system & application junk: user caches, logs, the
/// per-user temp directories, and (best-effort) user-deletable system caches.
public struct SystemJunkModule: CleanupModule {
    public let id = "system"
    public let title = "System & App Junk"
    public let systemImage = "macwindow"

    public static let userCaches = CleanupCategory(id: "system.caches", title: "User & App Caches", systemImage: "shippingbox")
    public static let logs = CleanupCategory(id: "system.logs", title: "Logs", systemImage: "doc.text")
    public static let temp = CleanupCategory(id: "system.temp", title: "Temporary Files", systemImage: "clock.arrow.circlepath")
    public static let systemCaches = CleanupCategory(id: "system.systemCaches", title: "System Caches", systemImage: "gearshape.2")

    public var categories: [CleanupCategory] { [Self.userCaches, Self.logs, Self.temp, Self.systemCaches] }

    private let scanner: DirectoryJunkScanner
    public var safeRoots: [URL] { scanner.roots.map(\.url) }

    public init(roots: [DirectoryJunkScanner.ScanRoot] = SystemJunkModule.standardRoots()) {
        scanner = DirectoryJunkScanner(moduleID: id, roots: roots, removalMode: .delete, defaultSelected: true)
    }

    public func scan(context: ScanContext, progress: @Sendable @escaping (Double) -> Void) async -> ModuleScanResult {
        await scanner.scan(context: context, progress: progress)
    }

    public func reassess(_ item: CleanupItem, context: ScanContext) -> CleanupItem? {
        scanner.reassess(item, context: context)
    }

    /// Policy for `~/Library/Caches`: per-app folders are matched to running
    /// apps, and anything used within the last hour may be in use.
    public static let userCachesPolicy = DirectoryJunkScanner.RootPolicy(
        matchItemsToRunningApps: true, activityWindow: 3_600)
    /// Logs are harmless to delete: no location rules.
    public static let logsPolicy = DirectoryJunkScanner.RootPolicy.none
    /// `$TMPDIR` (`…/T`): macOS itself only purges temp items idle for 3 days.
    public static let tempPolicy = DirectoryJunkScanner.RootPolicy(
        matchItemsToRunningApps: true, activityWindow: 3 * 86_400)
    /// `DARWIN_USER_CACHE_DIR` (`…/C`): managed by macOS daemons.
    public static let darwinCachePolicy = DirectoryJunkScanner.RootPolicy(
        matchItemsToRunningApps: true, activityWindow: 3_600, isMacOSManaged: true)
    /// `/Library/Caches`: shared by every user account.
    public static let systemCachesPolicy = DirectoryJunkScanner.RootPolicy(isSharedSystemWide: true)

    /// The real on-disk locations scanned on this machine.
    public static func standardRoots() -> [DirectoryJunkScanner.ScanRoot] {
        let home = SystemPaths.home
        let caches = home.appendingPathComponent("Library/Caches")
        // Package-manager caches inside ~/Library/Caches (Homebrew, pip, Yarn,
        // CocoaPods) are Developer roots: offer them there only, never twice.
        var cachesPolicy = userCachesPolicy
        cachesPolicy.excludedChildNames = Set(DeveloperModule.standardRoots()
            .map(\.url)
            .filter { $0.deletingLastPathComponent().standardizedFileURL == caches.standardizedFileURL }
            .map(\.lastPathComponent))
        var roots: [DirectoryJunkScanner.ScanRoot] = [
            .init(url: caches, categoryID: userCaches.id, policy: cachesPolicy),
            .init(url: home.appendingPathComponent("Library/Logs"), categoryID: logs.id,
                  policy: logsPolicy),
        ]
        if let temp = SystemPaths.darwinUserDir(_CS_DARWIN_USER_TEMP_DIR) {
            roots.append(.init(url: temp, categoryID: Self.temp.id, policy: tempPolicy))
        }
        if let cache = SystemPaths.darwinUserDir(_CS_DARWIN_USER_CACHE_DIR) {
            roots.append(.init(url: cache, categoryID: Self.temp.id, policy: darwinCachePolicy))
        }
        // Best-effort: user-deletable entries only; the rest are surfaced as
        // "needs elevated access" by the scanner's writability gate.
        roots.append(.init(url: URL(fileURLWithPath: "/Library/Caches"), categoryID: systemCaches.id,
                           policy: systemCachesPolicy))
        return roots
    }
}
