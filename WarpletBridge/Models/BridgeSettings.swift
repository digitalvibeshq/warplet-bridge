import Foundation
import ServiceManagement

/// Persisted application settings for Warplet Bridge.
struct BridgeSettings: Codable, Equatable, Sendable {
    static let defaultPort = 41937

    var port: Int

    init(port: Int = BridgeSettings.defaultPort) {
        self.port = port
    }
}

/// Manages macOS "Start on Launch" registration via `SMAppService.mainApp`.
enum LaunchAtLoginManager {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    static var statusDescription: String {
        switch SMAppService.mainApp.status {
        case .enabled:
            "Enabled"
        case .notRegistered:
            "Off"
        case .requiresApproval:
            "Requires approval in System Settings"
        case .notFound:
            "Unavailable"
        @unknown default:
            "Unknown"
        }
    }

    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if SMAppService.mainApp.status == .enabled || SMAppService.mainApp.status == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
