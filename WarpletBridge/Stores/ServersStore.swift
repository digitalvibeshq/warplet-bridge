import AppKit
import Foundation
import Observation

/// `@Observable @MainActor` store owning configured MCP servers, per-server status,
/// introspected capabilities, live traffic, connected client sessions, crash resilience, and icons.
@MainActor
@Observable
final class ServersStore {
    private static let maxLogEntriesPerServer = 2000
    private static let maxTrafficEventsPerServer = 500
    private static let maxAutoRestartAttempts = 5
    private static let crashWindowSeconds: TimeInterval = 180

    private(set) var servers: [MCPServerConfig]
    var selectedServerID: UUID?
    private(set) var statuses: [UUID: ServerStatus] = [:]
    private(set) var logsByServer: [UUID: [LogEntry]] = [:]
    private(set) var capabilitiesByServer: [UUID: MCPServerCapabilitiesSnapshot] = [:]
    private(set) var inspectingServerIDs: Set<UUID> = []
    private(set) var trafficByServer: [UUID: [MCPTrafficEvent]] = [:]
    private(set) var sessionsByServer: [UUID: [MCPClientSession]] = [:]
    private(set) var crashCountsByServer: [UUID: Int] = [:]
    private(set) var restartingAtByServer: [UUID: Date] = [:]
    private(set) var iconsByServer: [UUID: NSImage] = [:]
    private(set) var firstLaunchDiscovered: [DiscoveredMCPServer] = []
    private(set) var isScanningFirstLaunch = false
    private(set) var hasScannedFirstLaunch = false
    private(set) var saveError: String?

    @ObservationIgnored private let configFile: ServerConfigFile
    @ObservationIgnored private let processManager: MCPProcessManager
    @ObservationIgnored private let configImporter: MCPConfigImporter
    @ObservationIgnored private let iconService: ServerIconService
    @ObservationIgnored private let crashNotifier: CrashNotificationService
    @ObservationIgnored private var lastBridgePort: Int = BridgeURL.defaultPort
    @ObservationIgnored private var recentCrashTimestamps: [UUID: [Date]] = [:]
    @ObservationIgnored private var restartTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var inspectTasks: [UUID: Task<Void, Never>] = [:]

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

        self.processManager.onLog = { [weak self] serverID, entry in
            self?.appendLog(entry, for: serverID)
        }
        self.processManager.onStatusChange = { [weak self] serverID, status in
            self?.handleStatusChange(status, for: serverID)
        }
        self.processManager.onSessionsChange = { [weak self] serverID, sessions in
            self?.sessionsByServer[serverID] = sessions
        }
        self.processManager.onTrafficEvent = { [weak self] serverID, event in
            self?.appendTrafficEvent(event, for: serverID)
        }
        self.processManager.onUnexpectedCrash = { [weak self] serverID, reasonText in
            self?.handleUnexpectedCrash(serverID: serverID, reasonText: reasonText)
        }

        preloadIcons(for: loadedServers)
    }

    // MARK: - Derived State

    var selectedServer: MCPServerConfig? {
        guard let selectedServerID else { return nil }
        return servers.first { $0.id == selectedServerID }
    }

    var runningServerCount: Int {
        servers.filter { status(for: $0.id).isRunning }.count
    }

    /// Unique external client names connected across all running servers (for the sidebar footer).
    var allConnectedClientNames: [String] {
        var seen: Set<String> = []
        var names: [String] = []
        for server in servers {
            for session in sessions(for: server.id) {
                let name = session.clientName
                if seen.insert(name).inserted {
                    names.append(name)
                }
            }
        }
        return names
    }

    func status(for serverID: UUID) -> ServerStatus {
        statuses[serverID] ?? .stopped
    }

    func logs(for serverID: UUID) -> [LogEntry] {
        logsByServer[serverID] ?? []
    }

    func capabilities(for serverID: UUID) -> MCPServerCapabilitiesSnapshot? {
        capabilitiesByServer[serverID]
    }

    func isInspecting(serverID: UUID) -> Bool {
        inspectingServerIDs.contains(serverID)
    }

    func traffic(for serverID: UUID) -> [MCPTrafficEvent] {
        trafficByServer[serverID] ?? []
    }

    func sessions(for serverID: UUID) -> [MCPClientSession] {
        sessionsByServer[serverID] ?? []
    }

    func crashCount(for serverID: UUID) -> Int {
        crashCountsByServer[serverID] ?? 0
    }

    func restartingAt(for serverID: UUID) -> Date? {
        restartingAtByServer[serverID]
    }

    func icon(for serverID: UUID) -> NSImage? {
        iconsByServer[serverID]
    }

    func callsPerMinute(for serverID: UUID, at now: Date = Date()) -> Int {
        guard let events = trafficByServer[serverID], !events.isEmpty else { return 0 }
        let cutoff = now.addingTimeInterval(-60)
        var count = 0
        for event in events {
            if event.timestamp >= cutoff {
                count += 1
            } else {
                break
            }
        }
        return count
    }

    func snapshotEntries() -> [BridgeRoutingSnapshot.Server] {
        servers.map { server in
            BridgeRoutingSnapshot.Server(config: server, status: status(for: server.id))
        }
    }

    // MARK: - Lifecycle

    func startAutoStartServers(bridgePort: Int) {
        lastBridgePort = bridgePort
        Task {
            await processManager.warmShellEnvironment()
            for server in servers where server.autoStart {
                startServer(id: server.id, bridgePort: bridgePort)
            }
        }
    }

    func shutdownAll() {
        for task in restartTasks.values { task.cancel() }
        restartTasks.removeAll()
        for task in inspectTasks.values { task.cancel() }
        inspectTasks.removeAll()
        processManager.stopAllSynchronously()
    }

    // MARK: - Runtime Check, Introspection & Import

    func resolveExecutable(_ command: String) async -> ExecutableLookup {
        await processManager.resolveExecutable(command)
    }

    func discoverImportableServers() async -> [DiscoveredMCPServer] {
        await configImporter.discoverAll()
    }

    func scanForFirstLaunchIfNeeded() {
        guard servers.isEmpty, !hasScannedFirstLaunch, !isScanningFirstLaunch else { return }
        isScanningFirstLaunch = true
        Task {
            let discovered = await configImporter.discoverAll()
            firstLaunchDiscovered = discovered
            isScanningFirstLaunch = false
            hasScannedFirstLaunch = true
        }
    }

    func inspectServer(id: UUID) {
        guard status(for: id).isRunning else { return }
        inspectTasks[id]?.cancel()
        inspectingServerIDs.insert(id)
        inspectTasks[id] = Task { [weak self] in
            guard let self else { return }
            let snapshot = await self.processManager.inspectCapabilities(serverID: id)
            guard !Task.isCancelled else { return }
            self.inspectingServerIDs.remove(id)
            if self.status(for: id).isRunning {
                self.capabilitiesByServer[id] = snapshot
            }
        }
    }

    func callTool(
        serverID: UUID,
        toolName: String,
        argumentsJSON: String
    ) async throws -> MCPToolCallResult {
        try await processManager.callTool(
            serverID: serverID,
            toolName: toolName,
            argumentsJSON: argumentsJSON
        )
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
        lastBridgePort = bridgePort
        var addedConfigs: [MCPServerConfig] = []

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
            addedConfigs.append(config)
        }

        if let firstAdded = addedConfigs.first {
            selectedServerID = firstAdded.id
        }
        persistServers()
        preloadIcons(for: addedConfigs)

        if startImmediately {
            for config in addedConfigs {
                startServer(id: config.id, bridgePort: bridgePort)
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
        preloadIcons(for: [normalized])
    }

    func updateServer(_ updated: MCPServerConfig, bridgePort: Int) {
        guard let index = servers.firstIndex(where: { $0.id == updated.id }) else { return }
        lastBridgePort = bridgePort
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

        if runtimeChanged {
            iconsByServer.removeValue(forKey: normalized.id)
            preloadIcons(for: [normalized])
        }

        if wasActive && runtimeChanged {
            startServer(id: normalized.id, bridgePort: bridgePort)
        }
    }

    func deleteServer(id: UUID) {
        cancelScheduledRestart(for: id)
        inspectTasks.removeValue(forKey: id)?.cancel()
        processManager.stop(serverID: id)
        servers.removeAll { $0.id == id }
        statuses.removeValue(forKey: id)
        logsByServer.removeValue(forKey: id)
        capabilitiesByServer.removeValue(forKey: id)
        inspectingServerIDs.remove(id)
        trafficByServer.removeValue(forKey: id)
        sessionsByServer.removeValue(forKey: id)
        crashCountsByServer.removeValue(forKey: id)
        restartingAtByServer.removeValue(forKey: id)
        recentCrashTimestamps.removeValue(forKey: id)
        iconsByServer.removeValue(forKey: id)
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
        lastBridgePort = bridgePort
        cancelScheduledRestart(for: id)
        guard let server = servers.first(where: { $0.id == id }) else { return }
        Task {
            await processManager.start(server: server, bridgePort: bridgePort)
        }
    }

    func stopServer(id: UUID) {
        cancelScheduledRestart(for: id)
        inspectTasks.removeValue(forKey: id)?.cancel()
        inspectingServerIDs.remove(id)
        processManager.stop(serverID: id)
    }

    func toggleServer(id: UUID, bridgePort: Int) {
        if status(for: id).isActive || restartingAtByServer[id] != nil {
            stopServer(id: id)
        } else {
            crashCountsByServer[id] = 0
            recentCrashTimestamps[id] = []
            startServer(id: id, bridgePort: bridgePort)
        }
    }

    func restartServer(id: UUID, bridgePort: Int) {
        crashCountsByServer[id] = 0
        recentCrashTimestamps[id] = []
        startServer(id: id, bridgePort: bridgePort)
    }

    func clearLogs(for serverID: UUID) {
        logsByServer[serverID] = []
    }

    func clearTraffic(for serverID: UUID) {
        trafficByServer[serverID] = []
    }

    // MARK: - Private

    private func handleStatusChange(_ status: ServerStatus, for serverID: UUID) {
        statuses[serverID] = status

        switch status {
        case .running:
            restartingAtByServer.removeValue(forKey: serverID)
            scheduleIntrospection(for: serverID)
        case .stopped, .stopping, .failed:
            inspectTasks.removeValue(forKey: serverID)?.cancel()
            inspectingServerIDs.remove(serverID)
            sessionsByServer[serverID] = []
        case .starting:
            restartingAtByServer.removeValue(forKey: serverID)
        }
    }

    private func scheduleIntrospection(for serverID: UUID) {
        inspectTasks[serverID]?.cancel()
        inspectingServerIDs.insert(serverID)
        inspectTasks[serverID] = Task { [weak self] in
            // Brief settle window for node/uvx/native processes before sending initialize + tools/list.
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self, self.status(for: serverID).isRunning else {
                self?.inspectingServerIDs.remove(serverID)
                return
            }
            let snapshot = await self.processManager.inspectCapabilities(serverID: serverID)
            guard !Task.isCancelled else { return }
            self.inspectingServerIDs.remove(serverID)
            if self.status(for: serverID).isRunning {
                self.capabilitiesByServer[serverID] = snapshot
            }
        }
    }

    private func handleUnexpectedCrash(serverID: UUID, reasonText: String) {
        guard let server = servers.first(where: { $0.id == serverID }) else { return }

        let now = Date()
        crashCountsByServer[serverID, default: 0] += 1

        var recent = (recentCrashTimestamps[serverID] ?? []).filter {
            now.timeIntervalSince($0) <= Self.crashWindowSeconds
        }
        recent.append(now)
        recentCrashTimestamps[serverID] = recent

        let attempt = recent.count
        if attempt <= Self.maxAutoRestartAttempts {
            let delaySeconds = min(32, 1 << attempt) // 2s, 4s, 8s, 16s, 32s
            restartingAtByServer[serverID] = now.addingTimeInterval(TimeInterval(delaySeconds))
            appendLog(
                LogEntry(
                    stream: .system,
                    message: "Auto-restarting in \(delaySeconds)s (attempt \(attempt) of \(Self.maxAutoRestartAttempts))..."
                ),
                for: serverID
            )
            crashNotifier.notifyCrash(
                serverName: server.name,
                reason: "Exited unexpectedly (\(reasonText))",
                restartDelaySeconds: delaySeconds
            )

            restartTasks[serverID]?.cancel()
            restartTasks[serverID] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard !Task.isCancelled, let self else { return }
                self.restartingAtByServer.removeValue(forKey: serverID)
                self.restartTasks.removeValue(forKey: serverID)
                guard let currentServer = self.servers.first(where: { $0.id == serverID }) else { return }
                await self.processManager.start(server: currentServer, bridgePort: self.lastBridgePort)
            }
        } else {
            restartingAtByServer.removeValue(forKey: serverID)
            appendLog(
                LogEntry(
                    stream: .system,
                    message: "Auto-restart paused after \(Self.maxAutoRestartAttempts) rapid crashes. Click Start to retry."
                ),
                for: serverID
            )
            crashNotifier.notifyCrash(
                serverName: server.name,
                reason: "Exited unexpectedly (\(reasonText))",
                restartDelaySeconds: nil
            )
        }
    }

    private func cancelScheduledRestart(for serverID: UUID) {
        restartTasks.removeValue(forKey: serverID)?.cancel()
        restartingAtByServer.removeValue(forKey: serverID)
    }

    private func preloadIcons(for configs: [MCPServerConfig]) {
        for config in configs {
            let serverID = config.id
            Task { [weak self] in
                guard let self else { return }
                if let image = await self.iconService.icon(for: config) {
                    if self.servers.contains(where: { $0.id == serverID }) {
                        self.iconsByServer[serverID] = image
                    }
                }
            }
        }
    }

    private func appendLog(_ entry: LogEntry, for serverID: UUID) {
        var list = logsByServer[serverID] ?? []
        list.append(entry)
        if list.count > Self.maxLogEntriesPerServer {
            list.removeFirst(list.count - Self.maxLogEntriesPerServer)
        }
        logsByServer[serverID] = list
    }

    private func appendTrafficEvent(_ event: MCPTrafficEvent, for serverID: UUID) {
        var list = trafficByServer[serverID] ?? []
        list.insert(event, at: 0)
        if list.count > Self.maxTrafficEventsPerServer {
            list.removeLast(list.count - Self.maxTrafficEventsPerServer)
        }
        trafficByServer[serverID] = list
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
