import Observation
import UserNotifications

@Observable
final class NotificationAuthorization {
    nonisolated deinit {}
    static let shared = NotificationAuthorization()
    private(set) var status = UNAuthorizationStatus.authorized
    @ObservationIgnored private var reading: Task<UNAuthorizationStatus, Never>?

    func refresh() async {
        if let reading { status = await reading.value; return }
        let task = Task { await UNUserNotificationCenter.current().notificationSettings().authorizationStatus }
        reading = task
        defer { reading = nil }
        let latest = await task.value
        if status != latest { status = latest }
    }
}
