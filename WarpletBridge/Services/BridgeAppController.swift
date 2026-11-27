import AppKit
import Foundation
import Observation

/// Central `@MainActor` coordinator owned by AppKit (`AppDelegate`) that orchestrates
/// server configs, `supergateway` child processes, live logs, Keychain token, and the Hummingbird HTTP server.
@MainActor
@Observable
final class BridgeAppController {
    private static let maxLogEntriesPerServer = 2000

    private(set) var servers: [MCPServerConfig] = []
    var selectedServerID: String?
    private(set) var statuses: [String: ServerStatus] = [:]
    private(set) var logsByServer: [String: [LogEntry]] = [:]
    private(set) var bridgeStatus: BridgeServerStatus = .stopped
    private(set) var settings: BridgeSettings
    private(set) var bearerToken: String
    private(set) var tokenStorageMode: BridgeTokenStore.StorageMode
    private(set) var startOnLaunch: Bool
    private(set) var lastError: String?

    private let store: ServerConfigStore
    private var processManager: MCPProcessManager!
    private var httpServer: BridgeHTTPServer!

    init(store: ServerConfigStore = ServerConfigStore()) {
        self.store = store
        let loadedSettings = store.loadSettings()
        self.settings = loadedSettings

        let loadedToken = BridgeTokenStore.loadOrCreateToken()
        self.bearerToken = loadedToken.token
        self.tokenStorageMode = loadedToken.mode
        BridgeTokenStore.savePort(loadedSettings.port)

        self.startOnLaunch = LaunchAtLoginManager.isEnabled
        let loadedServers = store.loadServers()
        self.servers = loadedServers
        self.selectedServerID = loadedServers.first?.id

        self.processManager = MCPProcessManager(
            onLog: { [weak self] serverID, entry in
                Task { @MainActor [weak self] in
                    self?.appendLog(entry, for: serverID)
                }
            },
            onStatusChange: { [weak self] serverID, status in
                Task { @MainActor [weak self] in
                    self?.statuses[serverID] = status
                }
            }
        )

        self.httpServer = BridgeHTTPServer(
            snapshotProvider: { [weak self] in
                await MainActor.run {
                    self?.makeRoutingSnapshot() ?? BridgeRoutingSnapshot(
                        port: BridgeSettings.defaultPort,
                        bearerToken: "",
                        servers: [],
                        runningPortsByID: [:],
                        configuredIDs: []
                    )
                }
            },
            onStatusChange: { [weak self] status in
                Task { @MainActor [weak self] in
                    self?.bridgeStatus = status
                }
            }
        )
    }

    // MARK: - Lifecycle

    func startOnAppLaunch() {
        startBridgeServer()
        Task {
            // Warm the login shell environment cache once in the background.
            _ = await ShellEnvironment.shared.environment()
            for server in servers where server.autoStart {
                startServer(id: server.id)
            }
        }
    }

    func shutdownAll() {
        httpServer.shutdownClient()
        processManager.stopAllSynchronously()
    }

    // MARK: - Bridge HTTP Server & Settings

    func startBridgeServer() {
        httpServer.start(port: settings.port)
    }

    func restartBridgeServer() {
        httpServer.stop()
        httpServer.start(port: settings.port)
    }

    func updatePort(_ newPort: Int) {
        guard (1024...65535).contains(newPort) else {
            lastError = "Port must be between 1024 and 65535."
            return
        }
        guard newPort != settings.port else { return }
        settings.port = newPort
        persistSettings()
        BridgeTokenStore.savePort(newPort)
        restartBridgeServer()
    }

    func regenerateToken() {
        let newToken = BridgeTokenStore.generateToken()
        let mode = BridgeTokenStore.saveToken(newToken)
        bearerToken = newToken
        tokenStorageMode = mode
    }

    func setStartOnLaunch(_ enabled: Bool) {
        do {
            try LaunchAtLoginManager.setEnabled(enabled)
            startOnLaunch = LaunchAtLoginManager.isEnabled
            lastError = nil
        } catch {
            startOnLaunch = LaunchAtLoginManager.isEnabled
            lastError = "Failed to update Start on Launch: \(error.localizedDescription)"
        }
    }

    func refreshLaunchAtLoginStatus() {
        startOnLaunch = LaunchAtLoginManager.isEnabled
    }

    // MARK: - Server CRUD

    var selectedServer: MCPServerConfig? {
        guard let selectedServerID else { return nil }
        return servers.first { $0.id == selectedServerID }
    }

    func status(for serverID: String) -> ServerStatus {
        statuses[serverID] ?? .stopped
    }

    func logs(for serverID: String) -> [LogEntry] {
        logsByServer[serverID] ?? []
    }

    var runningServerCount: Int {
        servers.filter { status(for: $0.id).isRunning }.count
    }

    func addServer(_ config: MCPServerConfig) {
        var normalized = config
        normalized.id = uniqueSlug(for: normalized.id.isEmpty ? normalized.name : normalized.id)
        servers.append(normalized)
        selectedServerID = normalized.id
        persistServers()
    }

    func updateServer(originalID: String, updated: MCPServerConfig) {
        guard let index = servers.firstIndex(where: { $0.id == originalID }) else { return }
        let wasActive = status(for: originalID).isActive
        let previous = servers[index]

        var normalized = updated
        if normalized.id != originalID {
            normalized.id = uniqueSlug(for: normalized.id, excluding: originalID)
        }

        if wasActive {
            processManager.stop(serverID: originalID)
        }

        servers[index] = normalized

        if originalID != normalized.id {
            if let existingLogs = logsByServer.removeValue(forKey: originalID) {
                logsByServer[normalized.id] = existingLogs
            }
            statuses.removeValue(forKey: originalID)
            if selectedServerID == originalID {
                selectedServerID = normalized.id
            }
        }

        persistServers()

        let commandChanged = previous.command != normalized.command
            || previous.environment != normalized.environment
            || previous.workingDirectory != normalized.workingDirectory
            || previous.id != normalized.id

        if wasActive && commandChanged {
            Task {
                try? await Task.sleep(for: .milliseconds(300))
                startServer(id: normalized.id)
            }
        }
    }

    func deleteServer(id: String) {
        processManager.stop(serverID: id)
        servers.removeAll { $0.id == id }
        statuses.removeValue(forKey: id)
        logsByServer.removeValue(forKey: id)
        if selectedServerID == id {
            selectedServerID = servers.first?.id
        }
        persistServers()
    }

    func uniqueSlug(for candidate: String, excluding excludedID: String? = nil) -> String {
        let base = MCPServerConfig.makeSlug(from: candidate)
        let root = base.isEmpty ? "server" : base
        let existingIDs = Set(servers.map(\.id).filter { $0 != excludedID })
        if !existingIDs.contains(root) {
            return root
        }
        var suffix = 2
        while existingIDs.contains("\(root)-\(suffix)") {
            suffix += 1
        }
        return "\(root)-\(suffix)"
    }

    // MARK: - Process Control

    func startServer(id: String) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        let bridgePort = settings.port
        Task {
            await processManager.start(server: server, bridgePort: bridgePort)
        }
    }

    func stopServer(id: String) {
        processManager.stop(serverID: id)
    }

    func toggleServer(id: String) {
        if status(for: id).isActive {
            stopServer(id: id)
        } else {
            startServer(id: id)
        }
    }

    func restartServer(id: String) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        let bridgePort = settings.port
        processManager.stop(serverID: id)
        Task {
            try? await Task.sleep(for: .milliseconds(400))
            await processManager.start(server: server, bridgePort: bridgePort)
        }
    }

    func clearLogs(for serverID: String) {
        logsByServer[serverID] = []
    }

    func copyToPasteboard(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    // MARK: - Private Helpers

    private func appendLog(_ entry: LogEntry, for serverID: String) {
        var list = logsByServer[serverID] ?? []
        list.append(entry)
        if list.count > Self.maxLogEntriesPerServer {
            list.removeFirst(list.count - Self.maxLogEntriesPerServer)
        }
        logsByServer[serverID] = list
    }

    private func persistServers() {
        do {
            try store.saveServers(servers)
            lastError = nil
        } catch {
            lastError = "Failed to save servers: \(error.localizedDescription)"
        }
    }

    private func persistSettings() {
        do {
            try store.saveSettings(settings)
            lastError = nil
        } catch {
            lastError = "Failed to save settings: \(error.localizedDescription)"
        }
    }

    private func makeRoutingSnapshot() -> BridgeRoutingSnapshot {
        let port = settings.port
        var runningPorts: [String: Int] = [:]
        var entries: [BridgeRoutingSnapshot.ServerEntry] = []

        for server in servers {
            let currentStatus = status(for: server.id)
            if let internalPort = currentStatus.internalPort {
                runningPorts[server.id] = internalPort
            }
            entries.append(
                BridgeRoutingSnapshot.ServerEntry(
                    id: server.id,
                    name: server.name,
                    status: currentStatus.apiStatusString,
                    endpoint: server.endpointPath,
                    url: server.endpointURL(port: port),
                    transport: "streamable-http"
                )
            )
        }

        return BridgeRoutingSnapshot(
            port: port,
            bearerToken: bearerToken,
            servers: entries,
            runningPortsByID: runningPorts,
            configuredIDs: Set(servers.map(\.id))
        )
    }
}
