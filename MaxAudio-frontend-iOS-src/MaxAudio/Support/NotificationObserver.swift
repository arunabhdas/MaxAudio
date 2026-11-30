import Foundation

/// Delivers notifications to main-actor code. The Sendable payload is pulled
/// out of the notification first, so nothing non-Sendable crosses isolation.
@MainActor
final class NotificationObserver {
    private var tokens: [any NSObjectProtocol] = []

    func observe<Payload: Sendable>(
        _ name: Notification.Name,
        extract: @escaping @Sendable (Notification) -> Payload,
        handler: @escaping @MainActor (Payload) -> Void
    ) {
        let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notification in
            let payload = extract(notification)
            MainActor.assumeIsolated {
                handler(payload)
            }
        }
        tokens.append(token)
    }

    func observe(_ name: Notification.Name, handler: @escaping @MainActor () -> Void) {
        observe(name, extract: { _ in () }, handler: { _ in handler() })
    }

    isolated deinit {
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }
}
