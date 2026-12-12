import UIKit
import UserNotifications

/// Push notifications: "<chat> finished" and "<chat> needs you", sent by the Mac through Apple Push.
/// Tapping one opens that chat. While Omni is open, the chat you're looking at doesn't notify.
/// Permission prompts carry Approve and Deny: long-press the notification (Face ID first) to answer
/// without opening Omni.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    /// Set by the app model: hands over the device's push address, opens a chat, says which chat is on screen.
    @MainActor static var onToken: ((String) -> Void)?
    @MainActor static var onOpen: ((String) -> Void)?
    @MainActor static var currentChat: (() -> String?)?

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        // Both need the phone unlocked: they run commands on your Mac.
        let approve = UNNotificationAction(identifier: "approve", title: "Approve", options: [.authenticationRequired],
                                           icon: UNNotificationActionIcon(systemImageName: "checkmark.circle"))
        let deny = UNNotificationAction(identifier: "deny", title: "Deny", options: [.authenticationRequired, .destructive],
                                        icon: UNNotificationActionIcon(systemImageName: "xmark.circle"))
        let auto = UNNotificationAction(identifier: "auto", title: "Approve + Auto from now on", options: [.authenticationRequired],
                                        icon: UNNotificationActionIcon(systemImageName: "bolt.fill"))
        UNUserNotificationCenter.current().setNotificationCategories([
            UNNotificationCategory(identifier: "OMNI_PERMISSION", actions: [approve, deny], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "OMNI_APPROVAL", actions: [approve, auto, deny], intentIdentifiers: [], options: [])
        ])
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
        let info = response.notification.request.content.userInfo
        let id = info["chatId"] as? String
        let action = response.actionIdentifier
        if ["approve", "deny", "auto"].contains(action), let aid = info["approvalId"] as? String {
            Task {
                await AppDelegate.answer(approval: aid, chat: id ?? "", decision: action == "approve" ? "allow" : action)
                completionHandler()
            }
            return
        }
        Task { @MainActor in
            if let id, !id.isEmpty { AppDelegate.onOpen?(id) }
            completionHandler()
        }
    }

    /// Answers straight from the notification, even when Omni wasn't running: reads the Mac's address and key
    /// from the keychain rather than waiting for the app to start up. If it's already been answered (on the
    /// Mac, or the prompt went away), says so.
    static func answer(approval: String, chat: String, decision: String) async {
        let base = UserDefaults.standard.string(forKey: "baseURL") ?? Keychain.get("baseURL") ?? ""
        guard let token = Keychain.get("token"), let url = URL(string: base) else { return }
        let api = API(base: url, token: token)
        do {
            let _: OKResponse = try await api.post("/api/approvals/\(approval)", ["decision": decision, "sessionId": chat])
        } catch {
            let c = UNMutableNotificationContent()
            c.title = "Couldn't send your answer"
            c.body = (error as? APIError)?.status == 404 ? "It was already answered, or Claude stopped asking." : error.localizedDescription
            c.threadIdentifier = chat
            c.userInfo = ["chatId": chat]
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "answer-\(approval)", content: c, trigger: nil))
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
