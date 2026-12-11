import UIKit
import UserNotifications

/// Push notifications: "<chat> finished" and "<chat> needs you", sent by the Mac through Apple Push.
/// Tapping one opens that chat. While Omni is open, the chat you're looking at doesn't notify.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set by the app model: hands over the device's push address, opens a chat, says which chat is on screen.
    @MainActor static var onToken: ((String) -> Void)?
    @MainActor static var onOpen: ((String) -> Void)?
    @MainActor static var currentChat: (() -> String?)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        let t = deviceToken.map { String(format: "%02x", $0) }.joined()
        Task { @MainActor in AppDelegate.onToken?(t) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        print("push registration failed: \(error.localizedDescription)")
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let id = notification.request.content.userInfo["chatId"] as? String
        Task { @MainActor in
            let viewing = id != nil && id == AppDelegate.currentChat?()
            completionHandler(viewing ? [] : [.banner, .sound, .list])
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let id = response.notification.request.content.userInfo["chatId"] as? String
        Task { @MainActor in
            if let id, !id.isEmpty { AppDelegate.onOpen?(id) }
            completionHandler()
        }
    }
}

/// What the Mac says about push: whether it has Apple's push key, and how many phones are signed up.
struct PushStatus: Codable { var ready: Bool; var devices: Int; var error: String? }

/// A notification shown by the app itself, used while the Mac has no push key yet (works while Omni is open).
func localNotify(title: String, subtitle: String, body: String, chatId: String) {
    let c = UNMutableNotificationContent()
    c.title = title; c.subtitle = subtitle; c.body = body
    c.sound = .default
    c.threadIdentifier = chatId
    c.userInfo = ["chatId": chatId]
    UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "local-\(chatId)-\(Date().timeIntervalSince1970)", content: c, trigger: nil))
}
