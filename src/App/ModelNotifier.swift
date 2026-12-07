import UserNotifications

final class ModelNotifier {
    private var authorized = false
    func notify(_ title: String, _ body: String) {
        let center = UNUserNotificationCenter.current()
        if authorized { deliver(center, title, body); return }
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, _ in
            self?.authorized = true
            self?.deliver(center, title, body)
        }
    }
    private func deliver(_ center: UNUserNotificationCenter, _ title: String, _ body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        center.add(request)
    }
}
