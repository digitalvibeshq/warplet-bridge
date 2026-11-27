import Foundation

/// Errors thrown while bridging HTTP MCP requests to a stdio MCP server process.
enum MCPBridgeError: Error, Sendable {
    case serverNotRunning
    case invalidJSON(String)
    case missingSessionID
    case unknownSession
    case processExited
    case writeFailed(String)
    case timeout
}

/// Result of handling a Streamable HTTP `POST /mcp/<slug>` request.
enum MCPPostResult: Sendable {
    /// Request contained only JSON-RPC notifications/responses; reply `202 Accepted`.
    case accepted(sessionID: String)
    /// Request contained one or more JSON-RPC requests; reply with JSON or SSE payloads.
    case responses(sessionID: String, payloads: [Data], isBatch: Bool)
}

/// Manages lifecycle and per-session process isolation for all stdio MCP servers.
///
/// Architecture:
/// - Each started server runs a **primary/inspector** `StdioProcess` + `MCPJSONRPCBridge` to verify startup,
///   track uptime & crash notifications, and power the Overview capabilities inspector & tool playground.
/// - Each external HTTP client session (`Mcp-Session-Id`) gets its **own isolated** `StdioProcess` +
///   `MCPJSONRPCBridge` spawned on `initialize`, guaranteeing zero cross-client notification/sampling leakage
///   and independent protocol lifecycles.
/// - Idle external sessions (with no active SSE stream) are automatically reaped after `sessionIdleTimeout`.
@MainActor
final class MCPProcessManager {
    private static let sessionIdleTimeout: TimeInterval = 30 * 60 // 30 minutes
    private static let reaperInterval: Duration = .seconds(60)

    private final class SessionWorker {
        let id: String
        var clientName: String
        var clientVersion: String?
        let connectedAt: Date
        var lastActivityAt: Date
        let process: StdioProcess
        let bridge: MCPJSONRPCBridge
        var isStopping = false

        init(
            id: String,
            clientName: String,
            clientVersion: String?,
            process: StdioProcess,
            bridge: MCPJSONRPCBridge
        ) {
            self.id = id
            self.clientName = clientName
            self.clientVersion = clientVersion
            let now = Date()
            self.connectedAt = now
            self.lastActivityAt = now
            self.process = process
            self.bridge = bridge
        }

        var snapshot: MCPClientSession {
            MCPClientSession(
                id: id,
                clientName: clientName,
                clientVersion: clientVersion,
                connectedAt: connectedAt,
                lastActivityAt: lastActivityAt
            )
        }
    }

    private final class ManagedServer {
        let serverID: UUID
        let config: MCPServerConfig
        let resolvedExecutable: String
        let environment: [String: String]
        let primaryProcess: StdioProcess
        let primaryBridge: MCPJSONRPCBridge
        let startedAt: Date
        var isStopping = false
        var sessions: [String: SessionWorker] = [:]

        init(
            config: MCPServerConfig,
            resolvedExecutable: String,
            environment: [String: String],
            primaryProcess: StdioProcess,
            primaryBridge: MCPJSONRPCBridge,
            startedAt: Date
        ) {
            self.serverID = config.id
            self.config = config
            self.resolvedExecutable = resolvedExecutable
            self.environment = environment
            self.primaryProcess = primaryProcess
            self.primaryBridge = primaryBridge
            self.startedAt = startedAt
        }
    }

    private let shellEnvironment: ShellEnvironment
    private var managedServers: [UUID: ManagedServer] = [:]
    private var pendingStarts: [UUID: Task<Void, Never>] = [:]
    private var reaperTask: Task<Void, Never>?

    var onStatusChange: ((UUID, ServerStatus) -> Void)?
    var onLog: ((UUID, LogEntry) -> Void)?
    var onUnexpectedCrash: ((UUID, String) -> Void)?
    var onTrafficEvent: ((UUID, MCPTrafficEvent) -> Void)?
    var onSessionsChange: ((UUID, [MCPClientSession]) -> Void)?

    init(shellEnvironment: ShellEnvironment) {
        self.shellEnvironment = shellEnvironment
        startSessionReaper()
    }

    /// Resolves an executable name using the hydrated user login-shell PATH.
    func resolveExecutable(_ command: String) async -> ExecutableLookup {
        await shellEnvironment.resolveExecutable(command)
    }

    // MARK: - Server Lifecycle

    func isRunning(serverID: UUID) -> Bool {
        guard let managed = managedServers[serverID] else { return false }
        return !managed.isStopping
    }

    func start(server: MCPServerConfig) {
        let serverID = server.id
        pendingStarts[serverID]?.cancel()

        if managedServers[serverID] != nil {
            stop(serverID: serverID)
        }

        onStatusChange?(serverID, .starting)
        emitLog(serverID, stream: .system, message: "Starting \(server.commandLineDisplay)...")

        let task = Task { [weak self] in
            guard let self else { return }
            await self.launchPrimaryProcess(for: server)
        }
        pendingStarts[serverID] = task
    }

    func stop(serverID: UUID) {
        pendingStarts[serverID]?.cancel()
        pendingStarts.removeValue(forKey: serverID)

        guard let managed = managedServers.removeValue(forKey: serverID) else {
            onStatusChange?(serverID, .stopped)
            onSessionsChange?(serverID, [])
            return
        }

        managed.isStopping = true
        onStatusChange?(serverID, .stopping)

        let sessionCount = managed.sessions.count
        for session in managed.sessions.values {
            session.isStopping = true
            session.bridge.close()
            session.process.terminate()
        }
        managed.sessions.removeAll()
        onSessionsChange?(serverID, [])

        managed.primaryBridge.close()
        managed.primaryProcess.terminate()

        if sessionCount > 0 {
            emitLog(
                serverID,
                stream: .system,
                message: "Stopped primary process and \(sessionCount) client \(sessionCount == 1 ? "session" : "sessions")."
            )
        } else {
            emitLog(serverID, stream: .system, message: "Stopping process (PID \(managed.primaryProcess.pid))...")
        }
        onStatusChange?(serverID, .stopped)
    }

    func stopAllSync() {
        reaperTask?.cancel()
        reaperTask = nil

        for task in pendingStarts.values {
            task.cancel()
        }
        pendingStarts.removeAll()

        let all = Array(managedServers.values)
        managedServers.removeAll()

        for managed in all {
            managed.isStopping = true
            for session in managed.sessions.values {
                session.isStopping = true
                session.bridge.close()
                session.process.terminateImmediatelySync()
            }
            managed.sessions.removeAll()
            managed.primaryBridge.close()
            managed.primaryProcess.terminateImmediatelySync()
        }
    }

    // MARK: - Streamable HTTP Bridge Entry Points (One Stdio Process Per Session)

    func handlePost(
        serverID: UUID,
        body: Data,
        sessionID: String?
    ) async throws -> MCPPostResult {
        guard let managed = managedServers[serverID], !managed.isStopping else {
            throw MCPBridgeError.serverNotRunning
        }

        let rawJSON: Any
        do {
            rawJSON = try JSONSerialization.jsonObject(with: body, options: [])
        } catch {
            throw MCPBridgeError.invalidJSON(error.localizedDescription)
        }

        let isBatch: Bool
        let messages: [[String: Any]]
        if let single = rawJSON as? [String: Any] {
            isBatch = false
            messages = [single]
        } else if let array = rawJSON as? [[String: Any]], !array.isEmpty {
            isBatch = true
            messages = array
        } else {
            throw MCPBridgeError.invalidJSON("Expected a JSON-RPC object or non-empty array")
        }

        let initMessage = messages.first { ($0["method"] as? String) == "initialize" }
        let session: SessionWorker
        if let initMessage {
            let clientInfo = MCPTrafficAndSchemaParser.extractClientInfo(from: initMessage)
            let requestedID = (sessionID?.isEmpty == false) ? sessionID! : UUID().uuidString
            if let existing = managed.sessions[requestedID], !existing.isStopping {
                session = existing
                if let name = clientInfo.name {
                    session.clientName = name
                    session.clientVersion = clientInfo.version
                    emitSessionsUpdate(for: managed)
                }
            } else {
                session = try spawnSessionWorker(
                    in: managed,
                    sessionID: requestedID,
                    clientName: clientInfo.name ?? "MCP Client",
                    clientVersion: clientInfo.version
                )
            }
        } else if let provided = sessionID, !provided.isEmpty {
            guard let existing = managed.sessions[provided], !existing.isStopping else {
                throw MCPBridgeError.unknownSession
            }
            session = existing
        } else {
            throw MCPBridgeError.missingSessionID
        }

        session.lastActivityAt = Date()

        var responsePayloads: [Data] = []
        for message in messages {
            if JSONRPCWire.isRequest(message) {
                let startedAt = ContinuousClock.now
                let prepared = try session.bridge.prepareRequest(message)

                do {
                    let routed = try await session.bridge.sendPreparedRequest(prepared, timeout: .seconds(60))
                    let durationMs = elapsedMilliseconds(since: startedAt)
                    responsePayloads.append(routed.wireData)

                    let event = MCPTrafficAndSchemaParser.makeTrafficEvent(
                        serverID: serverID,
                        sessionID: session.id,
                        clientName: session.clientName,
                        metadata: prepared.metadata,
                        responseData: routed.wireData,
                        rpcErrorMessage: routed.rpcErrorMessage,
                        toolReturnedError: routed.toolReturnedError,
                        statusCode: 200,
                        durationMs: durationMs
                    )
                    onTrafficEvent?(serverID, event)
                } catch {
                    let durationMs = elapsedMilliseconds(since: startedAt)
                    let event = MCPTrafficAndSchemaParser.makeTrafficEvent(
                        serverID: serverID,
                        sessionID: session.id,
                        clientName: session.clientName,
                        metadata: prepared.metadata,
                        responseData: nil,
                        rpcErrorMessage: nil,
                        toolReturnedError: false,
                        statusCode: statusCode(for: error),
                        durationMs: durationMs,
                        forcedErrorMessage: error.localizedDescription
                    )
                    onTrafficEvent?(serverID, event)
                    throw error
                }
            } else {
                do {
                    try session.bridge.sendNotification(message)
                } catch {
                    throw MCPBridgeError.writeFailed(error.localizedDescription)
                }
            }
        }

        session.lastActivityAt = Date()

        if responsePayloads.isEmpty {
            return .accepted(sessionID: session.id)
        }
        return .responses(sessionID: session.id, payloads: responsePayloads, isBatch: isBatch)
    }

    func openEventStream(
        serverID: UUID,
        sessionID: String?
    ) async throws -> (sessionID: String, stream: AsyncStream<Data>) {
        guard let managed = managedServers[serverID], !managed.isStopping else {
            throw MCPBridgeError.serverNotRunning
        }
        guard let sessionID, !sessionID.isEmpty else {
            throw MCPBridgeError.missingSessionID
        }
        guard let session = managed.sessions[sessionID], !session.isStopping else {
            throw MCPBridgeError.unknownSession
        }

        session.lastActivityAt = Date()
        let stream = session.bridge.openSSEStream()
        return (session.id, stream)
    }

    func deleteSession(serverID: UUID, sessionID: String?) async throws {
        guard let managed = managedServers[serverID], !managed.isStopping else {
            throw MCPBridgeError.serverNotRunning
        }
        guard let sessionID, !sessionID.isEmpty else {
            throw MCPBridgeError.missingSessionID
        }
        guard let session = managed.sessions.removeValue(forKey: sessionID) else {
            throw MCPBridgeError.unknownSession
        }

        session.isStopping = true
        session.bridge.close()
        session.process.terminate()
        emitLog(
            serverID,
            stream: .system,
            message: "Closed client session for \(session.clientName) (\(shortID(session.id)))."
        )
        emitSessionsUpdate(for: managed)
    }

    // MARK: - Built-in Inspector & Tool Playground (Runs on Primary Worker)

    func inspectCapabilities(serverID: UUID) async -> MCPServerCapabilitiesSnapshot {
        guard let managed = managedServers[serverID], !managed.isStopping else {
            return MCPServerCapabilitiesSnapshot(
                serverName: nil,
                serverVersion: nil,
                tools: [],
                resources: [],
                prompts: [],
                inspectedAt: Date(),
                errorMessage: "Server is not running."
            )
        }

        do {
            try await managed.primaryBridge.ensureInitialized(timeout: .seconds(25))
        } catch {
            return MCPServerCapabilitiesSnapshot(
                serverName: managed.primaryBridge.serverName,
                serverVersion: managed.primaryBridge.serverVersion,
                tools: [],
                resources: [],
                prompts: [],
                inspectedAt: Date(),
                errorMessage: "Failed to initialize MCP session: \(error.localizedDescription)"
            )
        }

        var tools: [MCPToolInfo] = []
        var resources: [MCPResourceInfo] = []
        var prompts: [MCPPromptInfo] = []
        var toolsError: String?

        do {
            let response = try await managed.primaryBridge.sendInternalRequest(
                method: "tools/list",
                params: [:]
            )
            if let errorMessage = MCPTrafficAndSchemaParser.extractJSONRPCErrorMessage(from: response) {
                toolsError = errorMessage
            } else if let result = response["result"] as? [String: Any],
                      let rawTools = result["tools"] as? [[String: Any]] {
                tools = rawTools.compactMap(MCPTrafficAndSchemaParser.parseToolInfo)
            }
        } catch {
            toolsError = error.localizedDescription
        }

        if let response = try? await managed.primaryBridge.sendInternalRequest(
            method: "resources/list",
            params: [:],
            timeout: .seconds(10)
        ),
           MCPTrafficAndSchemaParser.extractJSONRPCErrorMessage(from: response) == nil,
           let result = response["result"] as? [String: Any],
           let rawResources = result["resources"] as? [[String: Any]] {
            resources = rawResources.compactMap(MCPTrafficAndSchemaParser.parseResourceInfo)
        }

        if let response = try? await managed.primaryBridge.sendInternalRequest(
            method: "prompts/list",
            params: [:],
            timeout: .seconds(10)
        ),
           MCPTrafficAndSchemaParser.extractJSONRPCErrorMessage(from: response) == nil,
           let result = response["result"] as? [String: Any],
           let rawPrompts = result["prompts"] as? [[String: Any]] {
            prompts = rawPrompts.compactMap(MCPTrafficAndSchemaParser.parsePromptInfo)
        }

        return MCPServerCapabilitiesSnapshot(
            serverName: managed.primaryBridge.serverName,
            serverVersion: managed.primaryBridge.serverVersion,
            tools: tools,
            resources: resources,
            prompts: prompts,
            inspectedAt: Date(),
            errorMessage: (tools.isEmpty && resources.isEmpty && prompts.isEmpty) ? toolsError : nil
        )
    }

    func callTool(
        serverID: UUID,
        toolName: String,
        argumentsJSON: [String: Any]
    ) async -> MCPToolCallResult {
        let startedAt = ContinuousClock.now
        guard let managed = managedServers[serverID], !managed.isStopping else {
            return MCPToolCallResult(
                isError: true,
                textContent: "Server is not running.",
                rawJSON: "{}",
                durationMs: 0,
                executedAt: Date()
            )
        }

        do {
            try await managed.primaryBridge.ensureInitialized(timeout: .seconds(25))
            let requestMessage: [String: Any] = [
                "jsonrpc": "2.0",
                "id": 0,
                "method": "tools/call",
                "params": [
                    "name": toolName,
                    "arguments": argumentsJSON,
                ],
            ]
            let prepared = try managed.primaryBridge.prepareRequest(requestMessage)
            let routed = try await managed.primaryBridge.sendPreparedRequest(prepared, timeout: .seconds(60))
            let durationMs = elapsedMilliseconds(since: startedAt)

            let event = MCPTrafficAndSchemaParser.makeTrafficEvent(
                serverID: serverID,
                sessionID: "playground",
                clientName: "Playground",
                metadata: prepared.metadata,
                responseData: routed.wireData,
                rpcErrorMessage: routed.rpcErrorMessage,
                toolReturnedError: routed.toolReturnedError,
                statusCode: 200,
                durationMs: durationMs
            )
            onTrafficEvent?(serverID, event)

            return MCPTrafficAndSchemaParser.parseToolCallResult(
                from: routed.wireData,
                durationMs: durationMs
            )
        } catch {
            let durationMs = elapsedMilliseconds(since: startedAt)
            return MCPToolCallResult(
                isError: true,
                textContent: error.localizedDescription,
                rawJSON: "{}",
                durationMs: durationMs,
                executedAt: Date()
            )
        }
    }

    // MARK: - Process Spawning & Exit Handling

    private func launchPrimaryProcess(for server: MCPServerConfig) async {
        let serverID = server.id
        var env = await shellEnvironment.environment()
        for (key, value) in server.environment {
            env[key] = value
        }

        let lookup = await shellEnvironment.resolveExecutable(server.command, extraPATH: env["PATH"])
        guard !Task.isCancelled else { return }

        let resolvedExecutable: String
        switch lookup {
        case .found(let path):
            resolvedExecutable = path
        case .notFound(let command):
            let message = "Executable '\(command)' not found on PATH."
            emitLog(serverID, stream: .system, message: message)
            onStatusChange?(serverID, .failed(message))
            pendingStarts.removeValue(forKey: serverID)
            return
        }

        do {
            let bridgeBox = BridgeBox()
            let process = try StdioProcess(
                executablePath: resolvedExecutable,
                arguments: server.args,
                environment: env,
                workingDirectory: server.workingDirectory,
                onStdoutLine: { lineData in
                    Task { @MainActor in
                        bridgeBox.bridge?.handleStdoutLine(lineData)
                    }
                },
                onStderrLine: { [weak self] line in
                    Task { @MainActor [weak self] in
                        self?.emitLog(serverID, stream: .stderr, message: line)
                    }
                },
                onExit: { [weak self] exitStatus in
                    Task { @MainActor [weak self] in
                        self?.handlePrimaryExit(serverID: serverID, exitStatus: exitStatus)
                    }
                }
            )

            let bridge = MCPJSONRPCBridge(process: process)
            bridge.onNonJSONStdout = { [weak self] text in
                self?.emitLog(serverID, stream: .stdout, message: text)
            }
            bridgeBox.bridge = bridge

            let startedAt = Date()
            let managed = ManagedServer(
                config: server,
                resolvedExecutable: resolvedExecutable,
                environment: env,
                primaryProcess: process,
                primaryBridge: bridge,
                startedAt: startedAt
            )
            managedServers[serverID] = managed
            pendingStarts.removeValue(forKey: serverID)

            emitLog(
                serverID,
                stream: .system,
                message: "Started PID \(process.pid) (\(resolvedExecutable))."
            )
            onStatusChange?(serverID, .running(pid: process.pid, startedAt: startedAt))
            onSessionsChange?(serverID, [])
        } catch {
            let message = "Failed to launch process: \(error.localizedDescription)"
            emitLog(serverID, stream: .system, message: message)
            onStatusChange?(serverID, .failed(message))
            pendingStarts.removeValue(forKey: serverID)
        }
    }

    @MainActor
    private final class BridgeBox {
        weak var bridge: MCPJSONRPCBridge?
    }

    private func spawnSessionWorker(
        in managed: ManagedServer,
        sessionID: String,
        clientName: String,
        clientVersion: String?
    ) throws -> SessionWorker {
        let serverID = managed.serverID
        let tag = shortID(sessionID)

        let bridgeBox = BridgeBox()
        let process: StdioProcess
        do {
            process = try StdioProcess(
                executablePath: managed.resolvedExecutable,
                arguments: managed.config.args,
                environment: managed.environment,
                workingDirectory: managed.config.workingDirectory,
                onStdoutLine: { lineData in
                    Task { @MainActor in
                        bridgeBox.bridge?.handleStdoutLine(lineData)
                    }
                },
                onStderrLine: { [weak self] line in
                    Task { @MainActor [weak self] in
                        self?.emitLog(serverID, stream: .stderr, message: "[\(tag)] \(line)")
                    }
                },
                onExit: { [weak self] exitStatus in
                    Task { @MainActor [weak self] in
                        self?.handleSessionExit(
                            serverID: serverID,
                            sessionID: sessionID,
                            exitStatus: exitStatus
                        )
                    }
                }
            )
        } catch {
            throw MCPBridgeError.writeFailed("Failed to spawn session process: \(error.localizedDescription)")
        }

        let bridge = MCPJSONRPCBridge(process: process)
        bridge.onNonJSONStdout = { [weak self] text in
            self?.emitLog(serverID, stream: .stdout, message: "[\(tag)] \(text)")
        }
        bridgeBox.bridge = bridge

        let worker = SessionWorker(
            id: sessionID,
            clientName: clientName,
            clientVersion: clientVersion,
            process: process,
            bridge: bridge
        )
        managed.sessions[sessionID] = worker

        emitLog(
            serverID,
            stream: .system,
            message: "Spawned isolated process (PID \(process.pid)) for \(clientName) (\(tag))."
        )
        emitSessionsUpdate(for: managed)
        return worker
    }

    private func handlePrimaryExit(serverID: UUID, exitStatus: StdioProcess.ExitStatus) {
        guard let managed = managedServers.removeValue(forKey: serverID) else {
            return
        }

        let wasStopping = managed.isStopping
        managed.isStopping = true

        // Tear down any client sessions tied to this server if the primary process died unexpectedly.
        for session in managed.sessions.values {
            session.isStopping = true
            session.bridge.close()
            session.process.terminate()
        }
        managed.sessions.removeAll()
        onSessionsChange?(serverID, [])
        managed.primaryBridge.close()

        if wasStopping {
            emitLog(serverID, stream: .system, message: "Process stopped.")
            onStatusChange?(serverID, .stopped)
            return
        }

        if exitStatus.isNormalZeroExit {
            emitLog(serverID, stream: .system, message: "Process exited cleanly (status 0).")
            onStatusChange?(serverID, .stopped)
        } else {
            let summary = exitStatus.summaryText
            emitLog(serverID, stream: .system, message: "Process crashed: \(summary).")
            onStatusChange?(serverID, .failed(summary))
            onUnexpectedCrash?(serverID, summary)
        }
    }

    private func handleSessionExit(
        serverID: UUID,
        sessionID: String,
        exitStatus: StdioProcess.ExitStatus
    ) {
        guard let managed = managedServers[serverID],
              let session = managed.sessions.removeValue(forKey: sessionID) else {
            return
        }

        session.bridge.close()
        if !session.isStopping && !managed.isStopping {
            emitLog(
                serverID,
                stream: .system,
                message: "Client session \(session.clientName) (\(shortID(sessionID))) exited: \(exitStatus.summaryText)."
            )
        }
        emitSessionsUpdate(for: managed)
    }

    // MARK: - Idle Session Reaper

    private func startSessionReaper() {
        reaperTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.reaperInterval)
                guard !Task.isCancelled, let self else { break }
                self.reapIdleSessions(now: Date())
            }
        }
    }

    private func reapIdleSessions(now: Date) {
        for managed in managedServers.values where !managed.isStopping {
            let expiredIDs = managed.sessions.values.compactMap { session -> String? in
                guard !session.bridge.hasActiveSSEStreams else { return nil }
                guard now.timeIntervalSince(session.lastActivityAt) >= Self.sessionIdleTimeout else {
                    return nil
                }
                return session.id
            }

            guard !expiredIDs.isEmpty else { continue }
            for sessionID in expiredIDs {
                guard let session = managed.sessions.removeValue(forKey: sessionID) else { continue }
                session.isStopping = true
                session.bridge.close()
                session.process.terminate()
                emitLog(
                    managed.serverID,
                    stream: .system,
                    message: "Reaped idle session for \(session.clientName) (\(shortID(session.id)))."
                )
            }
            emitSessionsUpdate(for: managed)
        }
    }

    // MARK: - Helpers

    private func emitSessionsUpdate(for managed: ManagedServer) {
        let snapshots = managed.sessions.values
            .map(\.snapshot)
            .sorted { $0.connectedAt < $1.connectedAt }
        onSessionsChange?(managed.serverID, snapshots)
    }

    private func emitLog(_ serverID: UUID, stream: LogEntry.Stream, message: String) {
        onLog?(serverID, LogEntry(stream: stream, message: message))
    }

    private func shortID(_ sessionID: String) -> String {
        String(sessionID.prefix(8))
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Int {
        let duration = start.duration(to: .now)
        let (seconds, attoseconds) = duration.components
        return max(0, Int(seconds * 1000) + Int(attoseconds / 1_000_000_000_000_000))
    }

    private func statusCode(for error: Error) -> Int {
        guard let bridgeError = error as? MCPBridgeError else { return 500 }
        switch bridgeError {
        case .serverNotRunning: return 503
        case .invalidJSON, .missingSessionID: return 400
        case .unknownSession: return 404
        case .processExited, .writeFailed: return 502
        case .timeout: return 504
        }
    }
}
