import Foundation
import os

/// The last check before anything is removed.
///
/// A scan's verdicts go stale: Xcode may have been opened, an app launched, or
/// a patch written into a cache folder since the user reviewed the list. Right
/// before cleaning, every selected item is re-assessed with a fresh context. An
/// item that is now *riskier* than when the user reviewed it — a higher severity
/// (unflagged → flagged, caution → danger) or any kind of warning the user has not
/// seen (e.g. its app started) — is held back, not removed; the user rescans to
/// review it. Items with the same or fewer warnings proceed exactly as reviewed.
public enum CleanPreflight {

    public static func check(_ items: [CleanupItem], in module: any CleanupModule,
                             context: ScanContext) -> (proceed: [CleanupItem], heldBack: [CleanFailure]) {
        guard !items.isEmpty else { return ([], []) }

        // Re-assessing walks each item again: do it in parallel, results by index.
        let fresh = OSAllocatedUnfairLock(initialState: [CleanupItem?](repeating: nil, count: items.count))
        DispatchQueue.concurrentPerform(iterations: items.count) { index in
            let rechecked = module.reassess(items[index], context: context)
            fresh.withLock { $0[index] = rechecked }
        }
        let rechecked = fresh.withLock { $0 }

        var proceed: [CleanupItem] = []
        var heldBack: [CleanFailure] = []
        for (original, now) in zip(items, rechecked) {
            guard let now, isRiskier(now, than: original) else {
                proceed.append(original)   // unchanged, lower, or can't re-check (guard still applies)
                continue
            }
            heldBack.append(CleanFailure(url: original.url, reason: reason(original: original, now: now)))
        }
        return (proceed, heldBack)
    }

    static func rank(_ severity: ItemWarning.Severity?) -> Int { severity?.rawValue ?? 0 }

    /// Higher severity, or a kind of warning that wasn't there when reviewed.
    static func isRiskier(_ now: CleanupItem, than original: CleanupItem) -> Bool {
        if rank(now.highestSeverity) > rank(original.highestSeverity) { return true }
        let seen = Set(original.warnings.map(\.kind))
        return now.warnings.contains { !seen.contains($0.kind) }
    }

    /// The most serious warning the user has not already seen.
    static func reason(original: CleanupItem, now: CleanupItem) -> String {
        let seen = Set(original.warnings.map(\.kind))
        let new = now.warnings.filter { !seen.contains($0.kind) }
        let worst = (new.isEmpty ? now.warnings : new).max { rank($0.severity) < rank($1.severity) }
        return "Changed since the scan: \(worst?.message ?? "now flagged"). Rescan to review it."
    }
}
