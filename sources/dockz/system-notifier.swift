import AppKit
import UserNotifications

/// macOS notifications for things that happen with no DockZ window open.
/// Permission is asked with the first one, never at launch. The framework
/// aborts a process that is not in an app bundle (`swift run`, the tests),
/// so there it does nothing.
@MainActor
final class SystemNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// The user clicked a notification.
    private let opened: @MainActor () -> Void
    private let center: UNUserNotificationCenter?

    init(opened: @escaping @MainActor () -> Void) {
        self.opened = opened
        center = Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
            ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
    }

    func post(title: String, body: String) {
        guard let center else { return }
        center.requestAuthorization(options: [.alert]) { granted, error in
            guard granted else {
                if let error { HostLog.write("notifications: \(error.localizedDescription)") }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification,
                                            withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done(.banner)
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.opened()
            done()
        }
    }
}
