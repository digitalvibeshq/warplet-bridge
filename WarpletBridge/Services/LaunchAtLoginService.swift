import Foundation
import ServiceManagement

/// Manages macOS login item registration via `SMAppService.mainApp`.
final class LaunchAtLoginService: Sendable {
    var state: LaunchAtLoginState {
        switch SMAppService.mainApp.status {
        case .enabled: .enabled
        case .notRegistered: .disabled
        case .requiresApproval: .requiresApproval
        case .notFound: .unavailable
        @unknown default: .unknown
        }
    }

    var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    func setEnabled(_ enabled: Bool) throws {
        let current = SMAppService.mainApp.status
        if enabled {
            if current != .enabled {
                try SMAppService.mainApp.register()
            }
        } else {
            if current == .enabled || current == .requiresApproval {
                try SMAppService.mainApp.unregister()
            }
        }
    }
}
