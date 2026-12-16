import Foundation
import UserNotifications

/// The local notification of a run that waits for the person to come back from another app (a message, a call): one line,
/// and a tap on it opens OneFlow, which then goes on with 小红书 or 微信 where it stopped (ScriptSession.pause).
enum RunNotice {
    static let identifier = "oneflow.publish.paused"

    static func requestQuietAccess() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined else { return }
            center.requestAuthorization(options: [.alert, .sound, .provisional]) { _, _ in }
        }
    }

    /// With the person at the 本机发布 page, where a question is expected: asks for banners and sound (also upgrades the quiet kind).
    static func requestFullAccess() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .notDetermined || settings.authorizationStatus == .provisional else { return }
            center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        }
    }

    static func paused() {
        let content = UNMutableNotificationContent()
        content.title = "OneFlow"
        content.body = "发布暂停了，点这里继续"
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: identifier, content: content, trigger: nil))
    }

    static func clear() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [identifier])
    }
}
