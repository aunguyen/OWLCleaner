import SwiftUI
import OWLCleanerKit

/// Visual language for OWLCleaner — a calm, dark, "deep-clean" palette.
enum Theme {
    static let accent = Color(red: 0.18, green: 0.80, blue: 0.74)   // teal
    static let accentWarm = Color(red: 0.98, green: 0.72, blue: 0.22) // owl amber
    static let danger = Color(red: 0.94, green: 0.38, blue: 0.36)

    static let gaugeGradient = AngularGradient(
        colors: [accent, accentWarm, accent],
        center: .center
    )

    static let bg = Color(nsColor: .windowBackgroundColor)
}

/// Human-readable byte sizes (e.g. "1.8 GB").
enum ByteFormat {
    static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowsNonnumericFormatting = false
        return formatter.string(fromByteCount: max(bytes, 0))
    }
}

// MARK: - Capacity and warning styling

extension Theme {
    /// Gauge colour for how full a drive is.
    static func color(for level: CapacityLevel) -> Color {
        switch level {
        case .normal: return accent
        case .low: return accentWarm
        case .critical: return danger
        }
    }

    static func color(for severity: ItemWarning.Severity) -> Color {
        switch severity {
        case .caution: return accentWarm
        case .danger: return danger
        }
    }

    static func symbol(for severity: ItemWarning.Severity) -> String {
        switch severity {
        case .caution: return "exclamationmark.circle.fill"
        case .danger: return "exclamationmark.triangle.fill"
        }
    }
}

extension ItemWarning.Severity {
    /// Short spoken name for VoiceOver.
    var accessibilityName: String {
        switch self {
        case .caution: return "Caution"
        case .danger: return "Warning"
        }
    }
}

extension CleanupItem {
    /// Warnings, most serious first (stable within a severity).
    var orderedWarnings: [ItemWarning] {
        warnings.enumerated()
            .sorted { lhs, rhs in
                lhs.element.severity != rhs.element.severity
                    ? lhs.element.severity > rhs.element.severity
                    : lhs.offset < rhs.offset
            }
            .map(\.element)
    }

    var primaryWarning: ItemWarning? { orderedWarnings.first }

    /// True when cleaning moves this item to the Trash instead of deleting it.
    var goesToTrash: Bool { removalMode == .trash }
}

/// Simple English plurals for counts in labels ("1 item", "3 items").
enum Plural {
    static func count(_ n: Int, _ singular: String, _ plural: String? = nil) -> String {
        "\(n) \(n == 1 ? singular : (plural ?? singular + "s"))"
    }
}
