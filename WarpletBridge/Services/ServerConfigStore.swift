import Foundation

/// Persists configured MCP servers and bridge settings as atomic JSON files in Application Support.
final class ServerConfigStore: Sendable {
    let baseDirectory: URL

    init(baseDirectory: URL? = nil) {
        if let baseDirectory {
            self.baseDirectory = baseDirectory
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
            self.baseDirectory = appSupport.appendingPathComponent("WarpletBridge", isDirectory: true)
        }
    }

    private var serversFileURL: URL {
        baseDirectory.appendingPathComponent("servers.json")
    }

    private var settingsFileURL: URL {
        baseDirectory.appendingPathComponent("settings.json")
    }

    func loadServers() -> [MCPServerConfig] {
        guard let data = try? Data(contentsOf: serversFileURL) else {
            return []
        }
        return (try? JSONDecoder().decode([MCPServerConfig].self, from: data)) ?? []
    }

    func saveServers(_ servers: [MCPServerConfig]) throws {
        try ensureDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(servers)
        try data.write(to: serversFileURL, options: .atomic)
    }

    func loadSettings() -> BridgeSettings {
        guard let data = try? Data(contentsOf: settingsFileURL),
              let settings = try? JSONDecoder().decode(BridgeSettings.self, from: data) else {
            return BridgeSettings()
        }
        return settings
    }

    func saveSettings(_ settings: BridgeSettings) throws {
        try ensureDirectoryExists()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(settings)
        try data.write(to: settingsFileURL, options: .atomic)
    }

    private func ensureDirectoryExists() throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
    }
}
