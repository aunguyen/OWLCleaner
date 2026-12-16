import SwiftUI
import AppKit

/// A native checkbox whose state always comes from the model.
///
/// A plain SwiftUI `Toggle` flips its own box when clicked. When a click only
/// *asks* to select (a flagged item opens a warning first) and the user then
/// cancels, nothing in the model changed, so the box could stay drawn as
/// checked. Here a click never changes the box itself: it reports the click,
/// and the box redraws only from `state`. It also supports the mixed state for
/// category rows.
struct ModelCheckbox: NSViewRepresentable {
    enum State: Equatable {
        case off, on, mixed

        init(selected: Int, of total: Int) {
            if selected == 0 { self = .off }
            else if selected >= total { self = .on }
            else { self = .mixed }
        }

        var controlState: NSControl.StateValue {
            switch self {
            case .off: return .off
            case .on: return .on
            case .mixed: return .mixed
            }
        }
    }

    var state: State
    var accessibilityLabel: String
    var action: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(checkboxWithTitle: "", target: context.coordinator,
                              action: #selector(Coordinator.clicked(_:)))
        button.allowsMixedState = true
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .vertical)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.state = state
        context.coordinator.action = action
        button.state = state.controlState
        button.isEnabled = context.environment.isEnabled
        button.setAccessibilityLabel(accessibilityLabel)
    }

    @MainActor
    final class Coordinator: NSObject {
        var state: State = .off
        var action: () -> Void = {}

        @objc func clicked(_ sender: NSButton) {
            // AppKit already advanced the box; put it back. The model decides.
            sender.state = state.controlState
            action()
        }
    }
}
