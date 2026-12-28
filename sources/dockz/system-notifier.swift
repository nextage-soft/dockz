import AppKit
import UserNotifications

/// macOS notifications for things that happen with no DockZ window open.
/// Permission is asked with the first one, never at launch. The framework
/// aborts a process that is not in an app bundle (`swift run`, the tests),
/// so there it does nothing.
@MainActor
final class SystemNotifier: NSObject, UNUserNotificationCenterDelegate {
    /// What a click on a notification leads to.
    enum Target: String {
        case extensions, appUpdate, vmResources
    }

    /// The user clicked a notification.
    private let opened: @MainActor (Target) -> Void
    private let center: UNUserNotificationCenter?
    private nonisolated static let targetKey = "target"

    init(opened: @escaping @MainActor (Target) -> Void) {
        self.opened = opened
        center = Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
            ? UNUserNotificationCenter.current() : nil
        super.init()
        center?.delegate = self
    }

    func post(title: String, body: String, target: Target) {
        guard let center else { return }
        center.requestAuthorization(options: [.alert]) { granted, error in
            guard granted else {
                center.getNotificationSettings { settings in
                    HostLog.write("notifications: not allowed (status \(settings.authorizationStatus.rawValue)) "
                        + (error?.localizedDescription ?? ""))
                }
                return
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.userInfo = [Self.targetKey: target.rawValue]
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
        // A dismissal is not reported. One left by an earlier DockZ has no target.
        let target = (response.notification.request.content.userInfo[Self.targetKey] as? String)
            .flatMap(Target.init(rawValue:)) ?? .extensions
        DispatchQueue.main.async {
            self.opened(target)
            done()
        }
    }
}
