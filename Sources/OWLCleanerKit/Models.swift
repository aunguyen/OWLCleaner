import Foundation

/// How a cleanup item should be removed.
///
/// Regenerable junk (caches, logs, temp) is hard-deleted. User files surfaced by
/// the Large & Old finder are moved to the Trash so they stay recoverable.
public enum RemovalMode: String, Sendable, Equatable, Codable {
    case delete
    case trash
}

/// A user-facing grouping of cleanable items within a module.
public struct CleanupCategory: Sendable, Equatable, Identifiable, Hashable, Codable {
    public let id: String
    public let title: String
    public let systemImage: String

    public init(id: String, title: String, systemImage: String) {
        self.id = id
        self.title = title
        self.systemImage = systemImage
    }
}

/// A single cleanable thing: a file or top-level directory the user can review and remove.
public struct CleanupItem: Sendable, Equatable, Identifiable, Hashable, Codable {
    public let id: String
    public let url: URL
    public let displayName: String
    public let sizeBytes: Int64
    public let categoryID: String
    public let moduleID: String
    public let removalMode: RemovalMode
    /// Items the user must opt *in* to (e.g. Large & Old files) start deselected.
    public let defaultSelected: Bool
    /// Optional neutral annotation shown in the UI (e.g. "→ Trash").
    public let note: String?
    /// Why this item may not be safe to remove. Any warning makes the item
    /// opt-in (never auto-selected) and the UI asks before it can be selected.
    public let warnings: [ItemWarning]

    public init(
        id: String? = nil,
        url: URL,
        displayName: String? = nil,
        sizeBytes: Int64,
        categoryID: String,
        moduleID: String,
        removalMode: RemovalMode = .delete,
        defaultSelected: Bool = true,
        note: String? = nil,
        warnings: [ItemWarning] = []
    ) {
        self.id = id ?? url.path
        self.url = url
        self.displayName = displayName ?? url.lastPathComponent
        self.sizeBytes = sizeBytes
        self.categoryID = categoryID
        self.moduleID = moduleID
        self.removalMode = removalMode
        self.defaultSelected = defaultSelected && warnings.isEmpty
        self.note = note
        self.warnings = warnings
    }

    /// True when the item carries at least one warning (it must be opted into).
    public var isFlagged: Bool { !warnings.isEmpty }

    /// The most serious warning level on this item, or nil if it is ordinary junk.
    public var highestSeverity: ItemWarning.Severity? { warnings.map(\.severity).max() }
}

/// A reason an item may not be safe to remove.
///
/// - `caution`: regenerable but costly, or possibly in use right now. Opt-in.
/// - `danger`: may hold irreplaceable data or break something. Opt-in, and if
///   the user chooses it anyway it is moved to the Trash rather than deleted.
public struct ItemWarning: Sendable, Hashable, Codable {

    public enum Severity: Int, Sendable, Hashable, Codable, Comparable {
        case caution = 1
        case danger = 2

        public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    public enum Kind: String, Sendable, Hashable, Codable {
        // caution
        /// Installed payloads, device symbols, ML models: safe but slow to get back.
        case costlyToRegenerate
        /// The app that owns this item is running.
        case appRunning
        /// Modified/used very recently, so something may be using it right now.
        case inUse
        /// Moved to the Trash only recently.
        case recentlyTrashed
        /// A cache macOS itself manages (system daemons).
        case systemManaged
        /// A system-wide location shared by every user account.
        case sharedSystemWide
        /// Part of a project's dependencies (node_modules, Pods, venv…).
        case projectDependency
        /// Synced with iCloud or another cloud provider.
        case cloudSynced
        // danger
        /// Documents, patches, git bundles, archives: work the user created.
        case userContent
        /// Keys, keychains, wallets, certificates.
        case credentials
        /// Disk images or virtual-machine disks (may be mounted or in use).
        case diskImage
        /// Live sockets/pipes: a running process is talking through it.
        case liveConnection
        /// The name suggests important data (backup, keychain, wallet…).
        case sensitiveName
        /// Inside an app's or the system's own data.
        case appData
        /// A database file (likely live app data).
        case database
        /// An in-progress document save or unsaved recording.
        case unsavedWork
    }

    public let kind: Kind
    public let severity: Severity
    /// One short, human-readable sentence (shown on the row and in alerts).
    public let message: String

    public init(kind: Kind, severity: Severity, message: String) {
        self.kind = kind
        self.severity = severity
        self.message = message
    }
}

/// Why a candidate path was not offered for cleaning.
public enum SkipReason: String, Sendable, Equatable, Codable {
    case permissionDenied
    case outsideSafeRoot
    case needsElevatedAccess
    case unreadable
}

public struct SkippedPath: Sendable, Equatable, Hashable, Codable {
    public let url: URL
    public let reason: SkipReason

    public init(url: URL, reason: SkipReason) {
        self.url = url
        self.reason = reason
    }
}

/// The result of scanning one module.
public struct ModuleScanResult: Sendable, Equatable {
    public let moduleID: String
    public let items: [CleanupItem]
    public let skipped: [SkippedPath]

    public init(moduleID: String, items: [CleanupItem], skipped: [SkippedPath] = []) {
        self.moduleID = moduleID
        self.items = items
        self.skipped = skipped
    }

    public var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.sizeBytes }
    }
}

/// A deletion that failed or was blocked, with a human-readable reason.
public struct CleanFailure: Sendable, Equatable, Hashable {
    public let url: URL
    public let reason: String

    public init(url: URL, reason: String) {
        self.url = url
        self.reason = reason
    }
}

/// The outcome of a clean run.
public struct CleanOutcome: Sendable, Equatable {
    public var removed: [URL]
    /// Bytes processed (deleted + moved to Trash).
    public var freedBytes: Int64
    public var failures: [CleanFailure]
    /// How many of `removed` were moved to the Trash (recoverable) rather than deleted.
    public var trashedCount: Int
    /// Bytes moved to the Trash. They are only reclaimed once the Trash is emptied.
    public var trashedBytes: Int64
    /// Items not removed because they became riskier between the scan and the
    /// clean (an app started, something new was written into them…).
    public var heldBack: [CleanFailure]

    public init(removed: [URL] = [], freedBytes: Int64 = 0, failures: [CleanFailure] = [],
                trashedCount: Int = 0, trashedBytes: Int64 = 0, heldBack: [CleanFailure] = []) {
        self.removed = removed
        self.freedBytes = freedBytes
        self.failures = failures
        self.trashedCount = trashedCount
        self.trashedBytes = trashedBytes
        self.heldBack = heldBack
    }

    public var removedCount: Int { removed.count }

    /// Bytes actually reclaimed now (deleted outright, not sitting in the Trash).
    public var deletedBytes: Int64 { freedBytes - trashedBytes }
}

/// A cleanup module scans a known-safe area and reports what it found.
///
/// Scanning runs off the main actor; the progress closure and all result types
/// are `Sendable` so results cross actor boundaries cleanly under Swift 6.
public protocol CleanupModule: Sendable {
    var id: String { get }
    var title: String { get }
    var systemImage: String { get }
    var categories: [CleanupCategory] { get }
    /// The directories this module is allowed to clean within.
    var safeRoots: [URL] { get }
    /// The guard used when cleaning this module's items. Cache modules use the
    /// default denylist (defense in depth); the Large & Old finder overrides this
    /// to operate on user files (recoverably, via Trash) within the chosen folder.
    func cleaningGuard() -> SafetyGuard
    /// Scan, assessing each item against `context` (current time, running apps).
    func scan(context: ScanContext, progress: @Sendable @escaping (Double) -> Void) async -> ModuleScanResult
    /// Re-assess one item from this module's last scan with a fresh context, just
    /// before it is cleaned. Nil when it cannot be re-checked.
    func reassess(_ item: CleanupItem, context: ScanContext) -> CleanupItem?
}

public extension CleanupModule {
    func cleaningGuard() -> SafetyGuard { SafetyGuard(safeRoots: safeRoots) }

    /// Default: no re-check (the item is returned as scanned).
    func reassess(_ item: CleanupItem, context: ScanContext) -> CleanupItem? { item }

    /// Scan with a default context: the current time and no known running apps.
    func scan(progress: @Sendable @escaping (Double) -> Void) async -> ModuleScanResult {
        await scan(context: ScanContext(), progress: progress)
    }
}

/// An app that was running when a scan started. A plain-value snapshot so the
/// Kit never touches AppKit; the app target builds it from `NSWorkspace`.
public struct RunningApp: Sendable, Hashable, Codable {
    public let bundleID: String?
    public let name: String?

    public init(bundleID: String?, name: String?) {
        self.bundleID = bundleID
        self.name = name
    }
}

/// Everything time- or environment-dependent a scan needs, injected so the
/// rules stay deterministic under test.
public struct ScanContext: Sendable {
    public var now: Date
    public var runningApps: [RunningApp]

    public init(now: Date = Date(), runningApps: [RunningApp] = []) {
        self.now = now
        self.runningApps = runningApps
    }
}

/// Splits a selection request into what can be selected immediately and what
/// needs the user's explicit confirmation first.
public enum SelectionGate {
    /// Of `items` not already in `selected`: the unflagged ones (select at once)
    /// and the flagged ones (warn first). Order is preserved.
    public static func partition(_ items: [CleanupItem], selected: Set<String>)
        -> (safe: [CleanupItem], flagged: [CleanupItem]) {
        let pending = items.filter { !selected.contains($0.id) }
        return (pending.filter { !$0.isFlagged }, pending.filter(\.isFlagged))
    }
}
