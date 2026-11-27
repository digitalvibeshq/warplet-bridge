import Foundation

/// Lifecycle state of the embedded localhost HTTP bridge server.
enum BridgeServerStatus: Equatable, Sendable {
    case stopped
    case starting
    case listening(port: Int)
    case failed(String)
}

/// Current state of the macOS Launch at Login registration (`SMAppService.mainApp`).
enum LaunchAtLoginState: Equatable, Sendable {
    case enabled
    case disabled
    case requiresApproval
    case unavailable
    case unknown
}

/// Typed errors returned when reading or writing the shared bridge token in Keychain.
enum BridgeKeychainError: Error, Equatable, Sendable {
    case missingEntitlement
    case unexpectedStatus(Int32)
    case invalidEncoding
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
