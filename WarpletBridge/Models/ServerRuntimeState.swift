import Foundation

/// Runtime lifecycle status of a managed MCP server process.
enum ServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case running(pid: Int32, startedAt: Date)
    case stopping
    case failed(String)

    var isActive: Bool {
        switch self {
        case .starting, .running:
            true
        case .stopped, .stopping, .failed:
            false
        }
    }

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var startedAt: Date? {
        if case .running(_, let date) = self { return date }
        return nil
    }

    var pid: Int32? {
        if case .running(let pid, _) = self { return pid }
        return nil
    }

    var apiStatusString: String {
        switch self {
        case .stopped: "stopped"
        case .starting: "starting"
        case .running: "running"
        case .stopping: "stopping"
        case .failed: "failed"
        }
    }
}

/// Lifecycle state of the local Warplet Bridge HTTP server (`127.0.0.1:<port>`).
enum BridgeServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case listening(port: Int)
    case failed(String)
}

/// Login item registration status exposed by the bridge store.
enum LaunchAtLoginState: Equatable, Sendable {
    case enabled
    case disabled
    case requiresApproval
    case unavailable
    case unknown
}

/// Errors encountered when reading or writing shared Keychain credentials.
enum BridgeKeychainError: Error, Equatable, Sendable {
    case missingEntitlement
    case unexpectedStatus(Int32)
    case invalidEncoding
}

/// Result of resolving a server executable against the user's shell PATH.
enum ExecutableLookup: Equatable, Sendable {
    case found(path: String)
    case notFound(command: String)
}

/// Known local MCP client configuration files supported for one-click import.
enum MCPConfigSource: String, CaseIterable, Hashable, Sendable {
    case claudeDesktop
    case cursor
    case vsCode
    case claudeCode
    case gemini
    case codex
}

/// Controls where Warplet Bridge appears in macOS (Dock, Menu Bar, or both).
enum AppPresentationMode: String, CaseIterable, Codable, Hashable, Sendable {
    case both
    case dock
    case menuBar

    var showsDockIcon: Bool {
        self == .both || self == .dock
    }

    var showsMenuBarItem: Bool {
        self == .both || self == .menuBar
    }
}

/// External Warplet links shared across menus and Settings.
enum WarpletLinks {
    static let websiteURL = URL(string: "https://warplet.app")!
    static let appStoreURL = URL(string: "https://apps.apple.com/us/app/warplet-connect-local-mcp/id6771262709?mt=12")!
    static let guidesURL = URL(string: "https://warplet.app/guides")!
}

/// A single timestamped log line captured from a managed server process or bridge lifecycle event.
struct LogEntry: Identifiable, Hashable, Sendable {
    enum Stream: String, Sendable {
        case stdout
        case stderr
        case system
    }

    let id: UUID = UUID()
    let timestamp: Date = Date()
    let stream: Stream
    let message: String
}
