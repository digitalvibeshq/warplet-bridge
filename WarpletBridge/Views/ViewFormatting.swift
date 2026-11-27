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

extension ServerDetailTab {
    var displayLabel: String {
        switch self {
        case .overview: "Overview"
        case .traffic: "Traffic"
        case .logs: "Logs"
        }
    }
}

extension ClientConfigFormat {
    var displayLabel: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .cursor: "Cursor"
        case .vsCode: "VS Code"
        case .curl: "curl"
        }
    }

    var instructionText: String {
        switch self {
        case .claudeCode:
            "Run this command in Terminal to register the server with Claude Code."
        case .cursor:
            "Add this entry to ~/.cursor/mcp.json."
        case .vsCode:
            "Add this entry to .vscode/mcp.json or your VS Code user mcp.json."
        case .curl:
            "Test the Streamable HTTP endpoint directly from Terminal."
        }
    }
}

/// Formats a process uptime relative to `now` (e.g. `12s`, `4m 18s`, `2h 15m`, `3d 4h`).
func formatUptime(since startDate: Date, now: Date = Date()) -> String {
    let totalSeconds = max(0, Int(now.timeIntervalSince(startDate)))
    if totalSeconds < 60 {
        return "\(totalSeconds)s"
    }
    let minutes = totalSeconds / 60
    let seconds = totalSeconds % 60
    if minutes < 60 {
        return "\(minutes)m \(seconds)s"
    }
    let hours = minutes / 60
    let remMinutes = minutes % 60
    if hours < 24 {
        return "\(hours)h \(remMinutes)m"
    }
    let days = hours / 24
    let remHours = hours % 24
    return "\(days)d \(remHours)h"
}

/// Formats connected external sessions into a concise header label like `"Used by Warplet · 2 sessions"`.
func formatConnectedClients(_ sessions: [MCPClientSession]) -> String? {
    guard !sessions.isEmpty else { return nil }
    var uniqueNames: [String] = []
    var seen: Set<String> = []
    for session in sessions {
        if seen.insert(session.clientName).inserted {
            uniqueNames.append(session.clientName)
        }
    }
    let clientPart: String
    if uniqueNames.count == 1 {
        clientPart = uniqueNames[0]
    } else if uniqueNames.count == 2 {
        clientPart = "\(uniqueNames[0]), \(uniqueNames[1])"
    } else {
        clientPart = "\(uniqueNames[0]) +\(uniqueNames.count - 1)"
    }
    let sessionWord = sessions.count == 1 ? "1 session" : "\(sessions.count) sessions"
    return "Used by \(clientPart) · \(sessionWord)"
}

/// Formats connected client names across all servers for the sidebar footer.
func formatFooterConnectedClients(_ names: [String]) -> String? {
    guard !names.isEmpty else { return nil }
    if names.count == 1 {
        return "\(names[0]) connected"
    }
    return "\(names[0]) +\(names.count - 1) connected"
}

/// Deterministic soft tint color for fallback server monograms in the sidebar.
func serverMonogramColor(for seed: String) -> Color {
    let palette: [Color] = [.blue, .indigo, .purple, .teal, .mint, .orange, .pink, .cyan]
    var hash = 5381
    for scalar in seed.unicodeScalars {
        hash = ((hash << 5) &+ hash) &+ Int(scalar.value)
    }
    return palette[abs(hash) % palette.count]
}

