import Foundation

/// Reclaims developer junk: Xcode DerivedData & device support, simulator caches,
/// and package-manager caches (npm, Yarn, pip, Homebrew, CocoaPods, Gradle).
/// All of these are regenerated on demand, so they are hard-deleted.
public struct DeveloperModule: CleanupModule {
    public let id = "developer"
    public let title = "Developer"
    public let systemImage = "hammer"

    public static let derivedData = CleanupCategory(id: "dev.derivedData", title: "Xcode DerivedData", systemImage: "cube.box")
    public static let deviceSupport = CleanupCategory(id: "dev.deviceSupport", title: "Device Support", systemImage: "iphone")
    public static let simulators = CleanupCategory(id: "dev.simulators", title: "Simulator Caches", systemImage: "apps.iphone")
    public static let packages = CleanupCategory(id: "dev.packages", title: "Package Manager Caches", systemImage: "shippingbox.circle")

    public var categories: [CleanupCategory] { [Self.derivedData, Self.deviceSupport, Self.simulators, Self.packages] }

    private let scanner: DirectoryJunkScanner
    public var safeRoots: [URL] { scanner.roots.map(\.url) }

    public init(roots: [DirectoryJunkScanner.ScanRoot] = DeveloperModule.standardRoots()) {
        scanner = DirectoryJunkScanner(moduleID: id, roots: roots, removalMode: .delete, defaultSelected: true)
    }

    public func scan(context: ScanContext, progress: @Sendable @escaping (Double) -> Void) async -> ModuleScanResult {
        await scanner.scan(context: context, progress: progress)
    }

    public func reassess(_ item: CleanupItem, context: ScanContext) -> CleanupItem? {
        scanner.reassess(item, context: context)
    }

    private static let xcode = "com.apple.dt.Xcode"

    /// DerivedData: opt-in while Xcode runs or after a build in the last hour.
    public static let derivedDataPolicy = DirectoryJunkScanner.RootPolicy(
        ownerBundleIDPrefixes: [xcode], activityWindow: 3_600)
    /// Device symbols: opt-in while Xcode runs (it may be reading them).
    public static let deviceSupportPolicy = DirectoryJunkScanner.RootPolicy(
        ownerBundleIDPrefixes: [xcode])
    /// Simulator caches: opt-in while Xcode or the Simulator runs.
    public static let simulatorPolicy = DirectoryJunkScanner.RootPolicy(
        ownerBundleIDPrefixes: [xcode, "com.apple.iphonesimulator"])
    /// npm / Yarn / pip / Homebrew / CocoaPods: opt-in if used in the last hour.
    public static let packageCachePolicy = DirectoryJunkScanner.RootPolicy(activityWindow: 3_600)
    /// Gradle: opt-in while Android Studio / a JetBrains IDE runs, or if used in the last hour.
    public static let gradlePolicy = DirectoryJunkScanner.RootPolicy(
        ownerBundleIDPrefixes: ["com.google.android.studio", "com.jetbrains."], activityWindow: 3_600)

    public static func standardRoots() -> [DirectoryJunkScanner.ScanRoot] {
        let home = SystemPaths.home
        func root(_ path: String, _ category: CleanupCategory,
                  _ policy: DirectoryJunkScanner.RootPolicy) -> DirectoryJunkScanner.ScanRoot {
            .init(url: home.appendingPathComponent(path), categoryID: category.id, policy: policy)
        }
        return [
            root("Library/Developer/Xcode/DerivedData", derivedData, derivedDataPolicy),
            root("Library/Developer/Xcode/iOS DeviceSupport", deviceSupport, deviceSupportPolicy),
            root("Library/Developer/Xcode/watchOS DeviceSupport", deviceSupport, deviceSupportPolicy),
            root("Library/Developer/Xcode/tvOS DeviceSupport", deviceSupport, deviceSupportPolicy),
            root("Library/Developer/CoreSimulator/Caches", simulators, simulatorPolicy),
            root(".npm/_cacache", packages, packageCachePolicy),
            root("Library/Caches/Yarn", packages, packageCachePolicy),
            root("Library/Caches/pip", packages, packageCachePolicy),
            root("Library/Caches/Homebrew", packages, packageCachePolicy),
            root("Library/Caches/CocoaPods", packages, packageCachePolicy),
            root(".gradle/caches", packages, gradlePolicy),
        ]
    }
}
