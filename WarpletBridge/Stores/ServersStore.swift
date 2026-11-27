import Foundation
import Observation

/// `@Observable @MainActor` store owning configured MCP servers, per-server status, and live logs.
@MainActor
@Observable
final class ServersStore {
    private static let maxLogEntriesPerServer = 2000

    private(set) var servers: [MCPServerConfig]
    var selectedServerID: UUID?
    private(set) var statuses: [UUID: ServerStatus] = [:]
    private(set) var logsByServer: [UUID: [LogEntry]] = [:]
    private(set) var saveError: String?

    @ObservationIgnored private let configFile: ServerConfigFile
    @ObservationIgnored private let processManager: MCPProcessManager
    @ObservationIgnored private let configImporter: MCPConfigImporter

    init(
        configFile: ServerConfigFile,
        processManager: MCPProcessManager,
        configImporter: MCPConfigImporter
    ) {
        self.configFile = configFile
        self.processManager = processManager
        self.configImporter = configImporter

        let loadedServers = configFile.loadServers()
        self.servers = loadedServers
        self.selectedServerID = loadedServers.first?.id

        self.processManager.onLog = { [weak self] serverID, entry in
            self?.appendLog(entry, for: serverID)
        }
        self.processManager.onStatusChange = { [weak self] serverID, status in
            self?.statuses[serverID] = status
        }
    }

    // MARK: - Derived State

    var selectedServer: MCPServerConfig? {
        guard let selectedServerID else { return nil }
        return servers.first { $0.id == selectedServerID }
    }

    var runningServerCount: Int {
        servers.filter { status(for: $0.id).isRunning }.count
    }

    func status(for serverID: UUID) -> ServerStatus {
        statuses[serverID] ?? .stopped
    }

    func logs(for serverID: UUID) -> [LogEntry] {
        logsByServer[serverID] ?? []
    }

    func snapshotEntries() -> [BridgeRoutingSnapshot.Server] {
        servers.map { server in
            BridgeRoutingSnapshot.Server(config: server, status: status(for: server.id))
        }
    }

    // MARK: - Lifecycle

    func startAutoStartServers(bridgePort: Int) {
        Task {
            await processManager.warmShellEnvironment()
            for server in servers where server.autoStart {
                startServer(id: server.id, bridgePort: bridgePort)
            }
        }
    }

    func shutdownAll() {
        processManager.stopAllSynchronously()
    }

    // MARK: - Runtime Check & Import

    func resolveExecutable(_ command: String) async -> ExecutableLookup {
        await processManager.resolveExecutable(command)
    }

    func discoverImportableServers() async -> [DiscoveredMCPServer] {
        await configImporter.discoverAll()
    }

    /// Returns an existing configured server that matches `parsed` by command+args or slug.
    func matchingExistingServer(for parsed: ParsedMCPServer) -> MCPServerConfig? {
        let normalizedCommand = parsed.command.trimmingCharacters(in: .whitespacesAndNewlines)
        if let byCommand = servers.first(where: {
            $0.command.trimmingCharacters(in: .whitespacesAndNewlines) == normalizedCommand
                && $0.args == parsed.args
        }) {
            return byCommand
        }
        let slug = MCPServerConfig.makeSlug(from: parsed.slug.isEmpty ? parsed.name : parsed.slug)
        if !slug.isEmpty, let bySlug = servers.first(where: { $0.slug == slug }) {
            return bySlug
        }
        return nil
    }

    func importServers(
        _ parsedServers: [ParsedMCPServer],
        startImmediately: Bool = false,
        bridgePort: Int = BridgeURL.defaultPort
    ) {
        guard !parsedServers.isEmpty else { return }
        var addedIDs: [UUID] = []

        for parsed in parsedServers {
            let slug = uniqueSlug(for: parsed.slug.isEmpty ? parsed.name : parsed.slug)
            let config = MCPServerConfig(
                id: UUID(),
                slug: slug,
                name: parsed.name.isEmpty ? slug : parsed.name,
                command: parsed.command,
                args: parsed.args,
                environment: parsed.environment,
                workingDirectory: parsed.workingDirectory,
                autoStart: true
            )
            servers.append(config)
            addedIDs.append(config.id)
        }

        if let firstAddedID = addedIDs.first {
            selectedServerID = firstAddedID
        }
        persistServers()

        if startImmediately {
            for id in addedIDs {
                startServer(id: id, bridgePort: bridgePort)
            }
        }
    }

    // MARK: - CRUD

    func addServer(_ config: MCPServerConfig) {
        var normalized = config
        normalized.slug = uniqueSlug(for: normalized.slug.isEmpty ? normalized.name : normalized.slug)
        servers.append(normalized)
        selectedServerID = normalized.id
        persistServers()
    }

    func updateServer(_ updated: MCPServerConfig, bridgePort: Int) {
        guard let index = servers.firstIndex(where: { $0.id == updated.id }) else { return }
        let previous = servers[index]
        let wasActive = status(for: updated.id).isActive

        var normalized = updated
        normalized.slug = uniqueSlug(
            for: normalized.slug.isEmpty ? normalized.name : normalized.slug,
            excluding: updated.id
        )
        servers[index] = normalized
        persistServers()

        let runtimeChanged = previous.command != normalized.command
            || previous.args != normalized.args
            || previous.environment != normalized.environment
            || previous.workingDirectory != normalized.workingDirectory

        if wasActive && runtimeChanged {
            startServer(id: normalized.id, bridgePort: bridgePort)
        }
    }

    func deleteServer(id: UUID) {
        processManager.stop(serverID: id)
        servers.removeAll { $0.id == id }
        statuses.removeValue(forKey: id)
        logsByServer.removeValue(forKey: id)
        if selectedServerID == id {
            selectedServerID = servers.first?.id
        }
        persistServers()
    }

    func uniqueSlug(for candidate: String, excluding excludedID: UUID? = nil) -> String {
        let base = MCPServerConfig.makeSlug(from: candidate)
        let root = base.isEmpty ? "server" : base
        let existingSlugs = Set(servers.filter { $0.id != excludedID }.map(\.slug))
        if !existingSlugs.contains(root) {
            return root
        }
        var suffix = 2
        while existingSlugs.contains("\(root)-\(suffix)") {
            suffix += 1
        }
        return "\(root)-\(suffix)"
    }

    // MARK: - Process Control

    func startServer(id: UUID, bridgePort: Int) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        Task {
            await processManager.start(server: server, bridgePort: bridgePort)
        }
    }

    func stopServer(id: UUID) {
        processManager.stop(serverID: id)
    }

    func toggleServer(id: UUID, bridgePort: Int) {
        if status(for: id).isActive {
            stopServer(id: id)
        } else {
            startServer(id: id, bridgePort: bridgePort)
        }
    }

    func restartServer(id: UUID, bridgePort: Int) {
        startServer(id: id, bridgePort: bridgePort)
    }

    func clearLogs(for serverID: UUID) {
        logsByServer[serverID] = []
    }

    // MARK: - Private

    private func appendLog(_ entry: LogEntry, for serverID: UUID) {
        var list = logsByServer[serverID] ?? []
        list.append(entry)
        if list.count > Self.maxLogEntriesPerServer {
            list.removeFirst(list.count - Self.maxLogEntriesPerServer)
        }
        logsByServer[serverID] = list
    }

    private func persistServers() {
        do {
            try configFile.saveServers(servers)
            saveError = nil
        } catch {
            saveError = error.localizedDescription
        }
    }
}
