import SwiftUI
import AppKit
import OWLCleanerKit

/// One cleanable item: checkbox, name, its most serious warning (if any), a
/// "moves to Trash" badge for danger items, and its size. Every row in the app
/// uses this, so every checkbox goes through the model's selection path.
struct ItemRow: View {
    @Environment(AppModel.self) private var model
    let item: CleanupItem
    /// Show the item's neutral note (e.g. a cache's caveat) when it has no warnings.
    var showsNote: Bool = true

    var body: some View {
        HStack(spacing: 8) {
            ModelCheckbox(
                state: model.isSelected(item) ? .on : .off,
                accessibilityLabel: item.displayName,
                action: toggle
            )
            .fixedSize()

            HStack(spacing: 8) {
                Text(item.displayName)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .layoutPriority(1)
                if let warning = item.primaryWarning {
                    WarningLabel(warning: warning, moreCount: item.warnings.count - 1)
                } else if showsNote, let note = item.note {
                    Text(note).font(.caption2).foregroundStyle(Theme.accentWarm).lineLimit(1)
                }
                Spacer(minLength: 8)
                if item.highestSeverity == .danger, item.goesToTrash {
                    TrashBadge()
                }
                Text(ByteFormat.string(item.sizeBytes))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: toggle)
        }
        .help(tooltip)
        .contextMenu { FileContextMenu(url: item.url) }
    }

    private func toggle() {
        if model.isSelected(item) {
            model.deselect([item])
        } else {
            model.requestSelection([item])
        }
    }

    private var tooltip: String {
        var lines = item.orderedWarnings.map { "• \($0.message)" }
        if item.highestSeverity == .danger, item.goesToTrash {
            lines.append("Moves to the Trash if cleaned, so it can be restored.")
        }
        if let note = item.note, !item.warnings.contains(where: { $0.message == note }) {
            lines.append(note)
        }
        lines.append(item.url.path)
        return lines.joined(separator: "\n")
    }
}

/// Severity icon plus the first warning message (and "+N" if there are more).
struct WarningLabel: View {
    let warning: ItemWarning
    var moreCount: Int = 0

    var body: some View {
        let tint = Theme.color(for: warning.severity)
        HStack(spacing: 4) {
            Image(systemName: Theme.symbol(for: warning.severity))
                .foregroundStyle(tint)
                .accessibilityLabel(warning.severity.accessibilityName)
            Text(warning.message)
                .foregroundStyle(tint)
                .lineLimit(1)
                .truncationMode(.tail)
            if moreCount > 0 {
                Text("+\(moreCount)")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("and \(Plural.count(moreCount, "more warning"))")
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }
}

/// Marks danger items: cleaning moves them to the Trash instead of deleting.
struct TrashBadge: View {
    var body: some View {
        Label("moves to Trash", systemImage: "trash")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Theme.danger)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.danger.opacity(0.14), in: Capsule())
            .fixedSize()
    }
}

/// Context menu for any file row: look at it before deciding.
struct FileContextMenu: View {
    let url: URL

    var body: some View {
        Button("Reveal in Finder") {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
        Button("Copy Path") {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(url.path, forType: .string)
        }
    }
}
