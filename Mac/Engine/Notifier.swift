import Foundation
import UserNotifications
import VideoLoaderKit

/// Local notifications on master and clients when a job finishes or fails.
enum Notifier {
    static func requestAuthorization() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ event: JobEvent) {
        post(title: event.notificationTitle, body: event.notificationBody, id: event.jobID.uuidString + "-" + event.state.rawValue)
    }

    static func post(title: String, body: String, id: String = UUID().uuidString) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }
}
