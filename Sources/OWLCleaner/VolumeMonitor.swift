import AppKit

/// Tells its owner when drive capacities may have changed: a drive was
/// mounted, unmounted or renamed, or `interval` passed (free space drifts as
/// apps write). `onChange` runs on the main actor.
///
/// Owns its observers and timer and tears both down when released, so a
/// monitor can never leak or fire twice for the same event.
final class VolumeMonitor {
    private let center: NotificationCenter
    private let tokens: [NSObjectProtocol]
    private let ticker: Task<Void, Never>

    @MainActor
    init(interval: Duration, onChange: @escaping @MainActor @Sendable () -> Void) {
        // Mount events are posted on NSWorkspace's own center, not the default one.
        let center = NSWorkspace.shared.notificationCenter
        let names: [Notification.Name] = [
            NSWorkspace.didMountNotification,
            NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ]
        self.center = center
        self.tokens = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onChange() }
            }
        }
        self.ticker = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                onChange()
            }
        }
    }

    deinit {
        ticker.cancel()
        for token in tokens { center.removeObserver(token) }
    }
}
