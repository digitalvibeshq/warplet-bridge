import AppKit
import SwiftUI

/// View-layer display formatting and pasteboard helpers.
@MainActor
func copyToPasteboard(_ string: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(string, forType: .string)
}

extension ServerStatus {
    var displayLabel: String {
        switch self {
        case .stopped: "Stopped"
        case .starting: "Starting..."
        case .running: "Running"
        case .stopping: "Stopping..."
        case .failed: "Failed"
        }
    }

    var badgeColor: Color {
        switch self {
        case .running: .green
        case .starting, .stopping: .orange
        case .failed: .red
        case .stopped: .secondary
        }
    }
}

extension BridgeServerStatus {
    var sidebarTitle: String {
        switch self {
        case .listening: "Bridge Active"
        case .starting: "Starting Bridge..."
        case .failed: "Bridge Error"
        case .stopped: "Bridge Stopped"
        }
    }

    var detailText: String {
        switch self {
        case .listening(let port):
            "Listening on \(BridgeURL.host):\(port)"
        case .starting:
            "Starting..."
        case .failed(let message):
            "Failed: \(message)"
        case .stopped:
            "Stopped"
        }
    }

    var indicatorColor: Color {
        switch self {
        case .listening: .green
        case .starting: .orange
        case .failed: .red
        case .stopped: .secondary
        }
    }
}

extension LaunchAtLoginState {
    var displayLabel: String {
        switch self {
        case .enabled:
            "Enabled"
        case .disabled:
            "Disabled"
        case .requiresApproval:
            "Requires Approval in System Settings"
        case .unavailable:
            "Unavailable (App Not Installed)"
        case .unknown:
            "Unknown"
        }
    }
}

extension BridgeKeychainError {
    var displayMessage: String {
        switch self {
        case .missingEntitlement:
            "Shared Keychain unavailable (missing signing entitlement). Using an ephemeral token for this session."
        case .unexpectedStatus(let status):
            "Shared Keychain error (OSStatus \(status))."
        case .invalidEncoding:
            "Shared Keychain returned unreadable data."
        }
    }
}
