import AppKit
import Combine
import UserNotifications
import os

/// Logs outcomes only.
private let logger = Logger(subsystem: "dev.huan.ClaudeUsageWidget", category: "alerts")

/// Posts the app's notifications. AlertPolicy decides what to say and when; this only talks to macOS.
@MainActor
final class AlertCenter: NSObject, ObservableObject {
    static let shared = AlertCenter()

    /// Whether macOS lets the app show notifications, for the note in Settings.
    @Published private(set) var permission: UNAuthorizationStatus = .notDetermined
    /// True when notifications for this app are turned off in System Settings.
    var isBlocked: Bool { permission == .denied }

    private let center = UNUserNotificationCenter.current()

    private override init() {
        super.init()
        center.delegate = self
        Task { await refreshPermission() }
    }

    func refreshPermission() async {
        permission = await center.notificationSettings().authorizationStatus
    }

    /// Asks once. macOS remembers the answer, and after that only System Settings can change it.
    func requestPermissionIfNeeded() {
        Task {
            await refreshPermission()
            guard permission == .notDetermined else { return }
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                logger.notice("Notification permission \(granted ? "granted" : "declined", privacy: .public)")
            } catch {
                // macOS also answers this way when the prompt was turned down or closed.
                logger.error("Notification permission not given: \(error.localizedDescription, privacy: .public)")
            }
            await refreshPermission()
        }
    }

    func post(_ alert: UsageAlert) {
        let content = UNMutableNotificationContent()
        content.title = alert.title
        if let subtitle = alert.subtitle { content.subtitle = subtitle }
        content.body = alert.body
        content.sound = .default
        // Replaces an earlier alert about the same limit, so a busy day doesn't stack up banners.
        content.threadIdentifier = alert.limit.rawValue
        let request = UNNotificationRequest(identifier: alert.id, content: content, trigger: nil)
        center.add(request) { error in
            if error != nil { logger.error("Couldn't post an alert") }
        }
    }

    /// Shows what an alert looks like, asking for permission first if macOS hasn't asked yet.
    func sendTest() {
        Task {
            await refreshPermission()
            if permission == .notDetermined {
                _ = try? await center.requestAuthorization(options: [.alert, .sound])
                await refreshPermission()
            }
            post(UsageAlert(id: "test-\(UUID().uuidString)", reason: .threshold(80), limit: .weekly,
                            title: "Weekly · all models: 80% used", subtitle: nil,
                            body: "This is a test alert. Real ones say when the limit resets."))
        }
    }

    /// Opens System Settings at this app's notification settings.
    func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)")
            ?? URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        NSWorkspace.shared.open(url)
    }
}

extension AlertCenter: UNUserNotificationCenterDelegate {
    /// Shows alerts even while one of the app's windows is in front.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Clicking an alert opens the dashboard.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        Task { @MainActor in
            Hotkeys.shared.showDashboard()
            completionHandler()
        }
    }
}
