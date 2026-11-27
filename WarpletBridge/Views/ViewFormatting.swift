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

extension ExecutableLookup {
    var statusMessage: String {
        switch self {
        case .found(let path):
            let name = URL(fileURLWithPath: path).lastPathComponent
            return "\(name) found at \(path)"
        case .notFound(let command):
            switch command.lowercased() {
            case "uvx", "uv":
                return "\(command) not found, install uv"
            case "npx", "node", "npm":
                return "\(command) not found, install Node.js"
            case "bunx", "bun":
                return "\(command) not found, install Bun"
            case "python", "python3":
                return "\(command) not found, install Python"
            case "deno":
                return "\(command) not found, install Deno"
            default:
                return "\(command) not found on PATH"
            }
        }
    }

    var isFound: Bool {
        if case .found = self { return true }
        return false
    }
}

extension MCPConfigSource {
    var displayName: String {
        switch self {
        case .claudeDesktop: "Claude Desktop"
        case .cursor: "Cursor"
        case .vsCode: "VS Code"
        case .claudeCode: "Claude Code"
        case .gemini: "Gemini / Antigravity"
        case .codex: "Codex"
        }
    }

    var shortPath: String {
        switch self {
        case .claudeDesktop: "~/Library/Application Support/Claude/claude_desktop_config.json"
        case .cursor: "~/.cursor/mcp.json"
        case .vsCode: "~/Library/Application Support/Code/User/mcp.json"
        case .claudeCode: "~/.claude.json"
        case .gemini: "~/.gemini"
        case .codex: "~/.codex/config.toml"
        }
    }
}

extension AppPresentationMode {
    var displayLabel: String {
        switch self {
        case .both: "Dock & Menu Bar"
        case .dock: "Dock"
        case .menuBar: "Menu Bar"
        }
    }
}
