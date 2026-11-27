import Foundation

/// Persists configured MCP servers as atomic JSON in Application Support.
final class ServerConfigFile: Sendable {
    private let baseDirectory: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        self.baseDirectory = appSupport.appendingPathComponent("WarpletBridge", isDirectory: true)
    }

    func loadServers() -> [MCPServerConfig] {
        load([MCPServerConfig].self, from: "servers.json") ?? []
    }

    func saveServers(_ servers: [MCPServerConfig]) throws {
        try save(servers, to: "servers.json")
    }

    private func load<T: Decodable>(_ type: T.Type, from filename: String) -> T? {
        let url = baseDirectory.appendingPathComponent(filename)
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<T: Encodable>(_ value: T, to filename: String) throws {
        try FileManager.default.createDirectory(at: baseDirectory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        try data.write(to: baseDirectory.appendingPathComponent(filename), options: .atomic)
    }
}
