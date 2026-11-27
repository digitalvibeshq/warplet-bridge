import Foundation
import Observation

/// `@Observable @MainActor` store owning configured MCP servers and their per-server `ServerRuntime` objects.
@MainActor
@Observable
final class ServersStore {
    private(set) var servers: [MCPServerConfig]
    var selectedServerID: UUID?
    private(set) var firstLaunchDiscovered: [DiscoveredMCPServer] = []
    private(set) var isScanningFirstLaunch = false
    private(set) var hasScannedFirstLaunch = false
    private(set) var saveError: String?

    /// Per-server observable runtime objects (not mutated on hot log/traffic ticks, only on server add/remove).
    private var runtimes: [UUID: ServerRuntime] = [:]

    @ObservationIgnored private let configFile: ServerConfigFile
    @ObservationIgnored private let processManager: MCPProcessManager
    @ObservationIgnored private let configImporter: MCPConfigImporter
    @ObservationIgnored private let iconService: ServerIconService
    @ObservationIgnored private let crashNotifier: CrashNotificationService

    init(
        configFile: ServerConfigFile,
        processManager: MCPProcessManager,
        configImporter: MCPConfigImporter,
        iconService: ServerIconService,
        crashNotifier: CrashNotificationService
    ) {
        self.configFile = configFile
        self.processManager = processManager
        self.configImporter = configImporter
        self.iconService = iconService
        self.crashNotifier = crashNotifier

        let loadedServers = configFile.loadServers()
        self.servers = loadedServers
        self.selectedServerID = loadedServers.first?.id

        for server in loadedServers {
            runtimes[server.id] = ServerRuntime()
        }

        self.processManager.onLog = { [weak self] serverID, entry in
            self?.runtime(for: serverID).enqueueLog(entry)
        }
        self.processManager.onStatusChange = { [weak self] serverID, status in
            self?.handleStatusChange(status, for: serverID)
        }
        self.processManager.onSessionsChange = { [weak self] serverID, sessions in
            self?.runtime(for: serverID).sessions = sessions
        }
        self.processManager.onTrafficEvent = { [weak self] serverID, event in
            self?.runtime(for: serverID).appendTrafficEvent(event)
        }
        self.processManager.onUnexpectedCrash = { [weak self] serverID, reasonText in
            self?.handleUnexpectedCrash(serverID: serverID, reasonText: reasonText)
        }

        preloadIcons(for: loadedServers)
    }

    // MARK: - Per-Server Runtime Access

    func runtime(for serverID: UUID) -> ServerRuntime {
        if let existing = runtimes[serverID] {
            return existing
        }
        let created = ServerRuntime()
        runtimes[serverID] = created
        return created
    }

    // MARK: - Derived State

    var selectedServer: MCPServerConfig? {
        guard let selectedServerID else { return nil }
        return servers.first { $0.id == selectedServerID }
    }

    var runningServerCount: Int {
        servers.filter { runtime(for: $0.id).status.isRunning }.count
    }

    /// Unique external client names connected across all running servers (for the sidebar footer).
    var allConnectedClientNames: [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for server in servers {
            for session in runtime(for: server.id).sessions {
                if seen.insert(session.clientName).inserted {
                    names.append(session.clientName)
                }
            }
        }
        return names
    }

    func status(for serverID: UUID) -> ServerStatus {
        runtime(for: serverID).status
    }

    func logs(for serverID: UUID) -> [LogEntry] {
        runtime(for: serverID).logs
    }

    func capabilities(for serverID: UUID) -> MCPServerCapabilitiesSnapshot? {
        runtime(for: serverID).capabilities
    }

    func isInspecting(serverID: UUID) -> Bool {
        runtime(for: serverID).isInspecting
    }

    func traffic(for serverID: UUID) -> [MCPTrafficEvent] {
        runtime(for: serverID).traffic
    }

    func sessions(for serverID: UUID) -> [MCPClientSession] {
        runtime(for: serverID).sessions
    }

    func crashCount(for serverID: UUID) -> Int {
        runtime(for: serverID).crashCount
    }

    func restartingAt(for serverID: UUID) -> Date? {
        runtime(for: serverID).restartingAt
    }

    func iconData(for serverID: UUID) -> Data? {
        runtime(for: serverID).iconData
    }

    func recentCallsPerMinute(for serverID: UUID, now: Date = Date()) -> Int {
        runtime(for: serverID).recentCallsPerMinute(now: now)
    }

    /// Returns a point-in-time list of server configs and runtime statuses for the HTTP router.
    func snapshotEntries() -> [BridgeRoutingSnapshot.Server] {
        servers.map { server in
            BridgeRoutingSnapshot.Server(config: server, status: status(for: server.id))
        }
    }

    // MARK: - CRUD

    func addServer(_ server: MCPServerConfig) {
        var copy = server
        copy.slug = uniqueSlug(for: copy.slug.isEmpty ? copy.name : copy.slug, excluding: nil)
        servers.append(copy)
        runtimes[copy.id] = ServerRuntime()
        selectedServerID = copy.id
        persistServers()
        loadIcon(for: copy)
    }

    func updateServer(_ server: MCPServerConfig) {
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else { return }
        var updated = server
        updated.slug = uniqueSlug(for: updated.slug.isEmpty ? updated.name : updated.slug, excluding: updated.id)
        let previous = servers[index]
        servers[index] = updated
        persistServers()

        let iconInputsChanged = previous.command != updated.command
            || previous.args != updated.args
            || previous.name != updated.name
        if iconInputsChanged {
            runtime(for: updated.id).iconData = nil
            loadIcon(for: updated)
        }

        let launchSettingsChanged = previous.command != updated.command
            || previous.args != updated.args
            || previous.environment != updated.environment
            || previous.workingDirectory != updated.workingDirectory

        if launchSettingsChanged, runtime(for: updated.id).status.isActive {
            restartServer(id: updated.id)
        }
    }

    func deleteServer(id: UUID) {
        if let rt = runtimes[id] {
            rt.cancelTasks()
        }
        processManager.stop(serverID: id)
        servers.removeAll { $0.id == id }
        runtimes.removeValue(forKey: id)
        if selectedServerID == id {
            selectedServerID = servers.first?.id
        }
        persistServers()
    }

    func clearLogs(for serverID: UUID) {
        runtime(for: serverID).clearLogs()
    }

    func clearTraffic(for serverID: UUID) {
        runtime(for: serverID).clearTraffic()
    }

    // MARK: - Process Lifecycle

    func startAutoStartServers() {
        for server in servers where server.autoStart {
            startServer(id: server.id)
        }
    }

    func startServer(id: UUID) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        let rt = runtime(for: id)
        rt.restartTask?.cancel()
        rt.restartTask = nil
        rt.restartingAt = nil
        rt.resetCrashStreak()
        processManager.start(server: server)
    }

    func stopServer(id: UUID) {
        let rt = runtime(for: id)
        rt.cancelTasks()
        rt.capabilities = nil
        processManager.stop(serverID: id)
    }

    func toggleServer(id: UUID) {
        let rt = runtime(for: id)
        if rt.status.isActive || rt.restartingAt != nil {
            stopServer(id: id)
        } else {
            startServer(id: id)
        }
    }

    func restartServer(id: UUID) {
        guard let server = servers.first(where: { $0.id == id }) else { return }
        let rt = runtime(for: id)
        rt.cancelTasks()
        rt.resetCrashStreak()
        rt.capabilities = nil
        processManager.stop(serverID: id)
        processManager.start(server: server)
    }

    func startAllServers() {
        for server in servers where !runtime(for: server.id).status.isActive {
            startServer(id: server.id)
        }
    }

    func stopAllServers() {
        for server in servers {
            let rt = runtime(for: server.id)
            rt.cancelTasks()
            rt.capabilities = nil
            if rt.status.isActive {
                processManager.stop(serverID: server.id)
            }
        }
    }

    func stopAllSync() {
        for rt in runtimes.values {
            rt.cancelTasks()
        }
        processManager.stopAllSync()
    }

    // MARK: - Introspection & Tool Playground

    func inspectCapabilities(for serverID: UUID) {
        let rt = runtime(for: serverID)
        guard rt.status.isRunning else { return }
        rt.inspectTask?.cancel()
        rt.isInspecting = true

        rt.inspectTask = Task { @MainActor [weak self, weak rt] in
            guard let self, let rt else { return }
            let snapshot = await self.processManager.inspectCapabilities(serverID: serverID)
            guard !Task.isCancelled else { return }
            rt.isInspecting = false
            rt.capabilities = snapshot
            rt.inspectTask = nil
        }
    }

    func callTool(
        serverID: UUID,
        toolName: String,
        argumentsJSON: [String: Any]
    ) async -> MCPToolCallResult {
        await processManager.callTool(
            serverID: serverID,
            toolName: toolName,
            argumentsJSON: argumentsJSON
        )
    }

    // MARK: - Config Discovery & Import

    func discoverLocalConfigs() async -> [DiscoveredMCPServer] {
        await configImporter.discoverAll()
    }

    func discoverImportableServers() async -> [DiscoveredMCPServer] {
        await discoverLocalConfigs()
    }

    /// Returns an existing configured server that matches `parsed` by slug or command line, if any.
    func matchingExistingServer(for parsed: ParsedMCPServer) -> MCPServerConfig? {
        let normalizedSlug = MCPServerConfig.makeSlug(from: parsed.slug.isEmpty ? parsed.name : parsed.slug)
        return servers.first { existing in
            existing.slug == normalizedSlug
                || (existing.command == parsed.command && existing.args == parsed.args)
        }
    }

    func scanForFirstLaunchIfNeeded() {
        guard servers.isEmpty, !hasScannedFirstLaunch, !isScanningFirstLaunch else { return }
        isScanningFirstLaunch = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let discovered = await self.discoverLocalConfigs()
            self.firstLaunchDiscovered = discovered
            self.isScanningFirstLaunch = false
            self.hasScannedFirstLaunch = true
        }
    }

    @discardableResult
    func importServers(
        _ parsedServers: [ParsedMCPServer],
        startImmediately: Bool = false
    ) -> [MCPServerConfig] {
        var added: [MCPServerConfig] = []
        for parsed in parsedServers {
            let slug = uniqueSlug(for: parsed.slug.isEmpty ? parsed.name : parsed.slug, excluding: nil)
            let config = MCPServerConfig(
                slug: slug,
                name: parsed.name.isEmpty ? slug : parsed.name,
                command: parsed.command,
                args: parsed.args,
                environment: parsed.environment,
                workingDirectory: parsed.workingDirectory,
                autoStart: true
            )
            servers.append(config)
            runtimes[config.id] = ServerRuntime()
            added.append(config)
        }

        if let first = added.first {
            selectedServerID = first.id
        }

        persistServers()
        preloadIcons(for: added)

        if startImmediately {
            for config in added {
                startServer(id: config.id)
            }
        }
        return added
    }

    // MARK: - Status, Crash Resilience & Icons

    private func handleStatusChange(_ status: ServerStatus, for serverID: UUID) {
        let rt = runtime(for: serverID)
        rt.status = status

        switch status {
        case .running:
            rt.restartingAt = nil
            rt.inspectTask?.cancel()
            rt.inspectTask = Task { @MainActor [weak self, weak rt] in
                try? await Task.sleep(for: .milliseconds(350))
                guard !Task.isCancelled, let self, let rt, rt.status.isRunning else { return }
                self.inspectCapabilities(for: serverID)
            }
        case .stopped, .failed:
            rt.inspectTask?.cancel()
            rt.inspectTask = nil
            rt.isInspecting = false
        case .starting, .stopping:
            break
        }
    }

    private func handleUnexpectedCrash(serverID: UUID, reasonText: String) {
        guard let server = servers.first(where: { $0.id == serverID }) else { return }
        let rt = runtime(for: serverID)

        switch rt.recordCrash(at: Date()) {
        case .giveUp(let attempts):
            rt.restartingAt = nil
            rt.enqueueLog(LogEntry(
                stream: .system,
                message: "Auto-restart paused after \(attempts) rapid crashes. Click Start to retry."
            ))
            crashNotifier.notifyCrash(
                serverName: server.name,
                reason: reasonText,
                restartDelaySeconds: nil
            )

        case .retry(let delaySeconds, let attempt, let maxAttempts):
            let targetDate = Date().addingTimeInterval(TimeInterval(delaySeconds))
            rt.restartingAt = targetDate
            rt.enqueueLog(LogEntry(
                stream: .system,
                message: "Restarting in \(delaySeconds)s (attempt \(attempt) of \(maxAttempts))..."
            ))

            crashNotifier.notifyCrash(
                serverName: server.name,
                reason: reasonText,
                restartDelaySeconds: delaySeconds
            )

            rt.restartTask?.cancel()
            rt.restartTask = Task { @MainActor [weak self, weak rt] in
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard !Task.isCancelled, let self, let rt else { return }
                rt.restartingAt = nil
                rt.restartTask = nil
                guard let currentServer = self.servers.first(where: { $0.id == serverID }) else { return }
                self.processManager.start(server: currentServer)
            }
        }
    }

    private func preloadIcons(for serversToLoad: [MCPServerConfig]) {
        for server in serversToLoad {
            loadIcon(for: server)
        }
    }

    private func loadIcon(for server: MCPServerConfig) {
        let serverID = server.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            if let data = await self.iconService.iconData(for: server) {
                self.runtime(for: serverID).iconData = data
            }
        }
    }

    // MARK: - Helpers

    private func persistServers() {
        do {
            try configFile.saveServers(servers)
            saveError = nil
        } catch {
            saveError = "Failed to save servers: \(error.localizedDescription)"
        }
    }

    func resolveExecutable(_ command: String) async -> ExecutableLookup {
        await processManager.resolveExecutable(command)
    }

    func uniqueSlug(for candidate: String, excluding excludedID: UUID? = nil) -> String {
        let base = MCPServerConfig.makeSlug(from: candidate)
        let taken = Set(
            servers
                .filter { $0.id != excludedID }
                .map(\.slug)
        )
        if !taken.contains(base) {
            return base
        }
        var suffix = 2
        while taken.contains("\(base)-\(suffix)") {
            suffix += 1
        }
        return "\(base)-\(suffix)"
    }
}
