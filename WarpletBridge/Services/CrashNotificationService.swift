import Foundation
import UserNotifications

/// Delivers macOS user notifications when a managed MCP server crashes unexpectedly.
@MainActor
final class CrashNotificationService {
    private var authorizationRequested = false

    /// Posts a notification describing an unexpected server crash and optional restart schedule.
    func notifyCrash(serverName: String, reason: String, restartDelaySeconds: Int?) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }

        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()

            var allowed = settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional
            if settings.authorizationStatus == .notDetermined && !authorizationRequested {
                authorizationRequested = true
                allowed = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            }

            guard allowed else { return }

            let content = UNMutableNotificationContent()
            content.title = "\(serverName) crashed"
            if let delay = restartDelaySeconds {
                content.body = "\(reason). Restarting automatically in \(delay)s."
            } else {
                content.body = "\(reason). Auto-restart paused after repeated crashes."
            }
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: "crash-\(UUID().uuidString)",
                content: content,
                trigger: nil
            )
            try? await center.add(request)
        }
    }
}
