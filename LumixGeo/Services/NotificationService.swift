import Foundation
import UserNotifications

@MainActor
final class NotificationService {
    private let center = UNUserNotificationCenter.current()

    func requestAuthorization(
        completion: @escaping @MainActor @Sendable (Bool) -> Void
    ) {
        center.requestAuthorization(options: [.alert]) { granted, _ in
            Task { @MainActor in
                completion(granted)
            }
        }
    }

    func notifySyncEstablished(cameraName: String) {
        let content = UNMutableNotificationContent()
        content.title = "LUMIX 定位已生效"
        content.body = "已开始向 \(cameraName) 写入当前位置。"

        let request = UNNotificationRequest(
            identifier: "lumixgeo.sync.\(UUID().uuidString)",
            content: content,
            trigger: nil
        )
        center.add(request)
    }
}
