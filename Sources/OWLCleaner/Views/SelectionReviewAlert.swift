import SwiftUI
import OWLCleanerKit

/// Asks before flagged items are selected. Attached once (at `DetailView`), it
/// serves every checkbox in the app: they all route flagged items into
/// `AppModel.pendingSelection`.
struct SelectionReviewAlert: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        let request = model.pendingSelection
        content.alert(
            Text(request.map(Self.title) ?? ""),
            isPresented: Binding(
                get: { model.pendingSelection != nil },
                set: { presented in
                    // Dismissed without a button (e.g. the window closed): cancel.
                    // Deferred, so a button action that runs after this setter
                    // still sees its request; the buttons clear it themselves.
                    guard !presented, let id = request?.id else { return }
                    Task { @MainActor in
                        if model.pendingSelection?.id == id { model.cancelSelection() }
                    }
                }
            ),
            presenting: request
        ) { request in
            Button(Self.confirmTitle(request), role: .destructive) {
                model.confirmSelection(request)
            }
            // Return must never mean "select the risky item": make Cancel the
            // default button explicitly rather than leaving it to the system.
            Button("Cancel", role: .cancel) {
                model.cancelSelection()
            }
            .keyboardShortcut(.defaultAction)
        } message: { request in
            Text(Self.message(request))
        }
    }

    static func title(_ request: AppModel.SelectionRequest) -> String {
        if request.items.count == 1, let item = request.items.first {
            return "\u{201C}\(item.displayName)\u{201D} may not be safe to delete"
        }
        return "\(request.items.count) items need review"
    }

    static func confirmTitle(_ request: AppModel.SelectionRequest) -> String {
        request.items.count == 1
            ? "Select Anyway"
            : "Select \(request.items.count) Flagged Items"
    }

    static func message(_ request: AppModel.SelectionRequest) -> String {
        if request.items.count == 1, let item = request.items.first {
            var text = item.orderedWarnings.map(\.message).joined(separator: "\n")
            if item.goesToTrash {
                text += "\n\nIt will be moved to the Trash so you can restore it."
            }
            return text
        }

        // Most serious first, then largest, so a danger item is never hidden
        // behind "…and N more".
        let ordered = request.items.sorted {
            ($0.highestSeverity?.rawValue ?? 0, $0.sizeBytes) > ($1.highestSeverity?.rawValue ?? 0, $1.sizeBytes)
        }
        let shown = ordered.prefix(4)
        var lines = shown.map { item in
            "• \(item.displayName) — \(item.primaryWarning?.message ?? "needs review")"
        }
        let more = request.items.count - shown.count
        if more > 0 { lines.append("…and \(more) more") }
        if request.items.contains(where: { $0.highestSeverity == .danger && $0.goesToTrash }) {
            lines.append("")
            lines.append("Items with serious warnings will be moved to the Trash so you can restore them.")
        }
        return lines.joined(separator: "\n")
    }
}

extension View {
    func selectionReviewAlert() -> some View { modifier(SelectionReviewAlert()) }
}
