import Foundation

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
/// - Session count per server is capped (`maxSessionsPerServer`) with LRU eviction of idle sessions, and
///   idle sessions (with no active SSE stream) are automatically reaped after `sessionIdleTimeout`.
@MainActor
final class MCPProcessManager {
    static let maxSessionsPerServer = 8
    private static let requestTimeout: Duration = .seconds(300)
    private static let sessionIdleTimeout: TimeInterval = 30 * 60 // 30 minutes
    private static let reaperInterval: Duration = .seconds(60)
    private static let maxPaginationPages = 50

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
        let validatedWorkingDirectory: String?
        let environment: [String: String]
        let primaryProcess: StdioProcess
        let primaryBridge: MCPJSONRPCBridge
        var isStopping = false
        var sessions: [String: SessionWorker] = [:]

        init(
            config: MCPServerConfig,
            resolvedExecutable: String,
            validatedWorkingDirectory: String?,
            environment: [String: String],
            primaryProcess: StdioProcess,
            primaryBridge: MCPJSONRPCBridge
        ) {
            self.serverID = config.id
            self.config = config
            self.resolvedExecutable = resolvedExecutable
            self.validatedWorkingDirectory = validatedWorkingDirectory
            self.environment = environment
            self.primaryProcess = primaryProcess
            self.primaryBridge = primaryBridge
        }
    }

    @MainActor
    private final class BridgeBox: @unchecked Sendable {
        weak var bridge: MCPJSONRPCBridge?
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

    func start(server: MCPServerConfig) {
        let serverID = server.id
        pendingStarts[serverID]?.cancel()

        if managedServers[serverID] != nil {
            stop(serverID: serverID)
        }

        onStatusChange?(serverID, .starting)
        emitLog(serverID, stream: .system, message: "Starting \(server.commandLineDisplay)...")

        pendingStarts[serverID] = Task { [weak self] in
            await self?.launchPrimaryProcess(for: server)
        }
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

        let (messages, isBatch) = try decodeJSONRPCMessages(from: body)
        let (session, spawnedNewSession) = try resolveOrSpawnSession(
            in: managed,
            messages: messages,
            sessionID: sessionID
        )
        session.lastActivityAt = Date()

        do {
            var responsePayloads: [Data] = []
            for message in messages {
                if JSONRPCWire.isRequest(message) {
                    let startedAt = ContinuousClock.now
                    let prepared = try session.bridge.prepareRequest(message)

                    do {
                        let routed = try await session.bridge.sendPreparedRequest(
                            prepared,
                            timeout: Self.requestTimeout
                        )
                        responsePayloads.append(routed.wireData)
                        recordTrafficEvent(
                            serverID: serverID,
                            sessionID: session.id,
                            clientName: session.clientName,
                            metadata: prepared.metadata,
                            routed: routed,
                            startedAt: startedAt
                        )
                    } catch {
                        recordTrafficError(
                            serverID: serverID,
                            sessionID: session.id,
                            clientName: session.clientName,
                            metadata: prepared.metadata,
                            error: error,
                            startedAt: startedAt
                        )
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
            return responsePayloads.isEmpty
                ? .accepted(sessionID: session.id)
                : .responses(sessionID: session.id, payloads: responsePayloads, isBatch: isBatch)
        } catch {
            if spawnedNewSession {
                terminateAndRemoveSession(
                    sessionID: session.id,
                    from: managed,
                    reason: "Closed failed session for \(session.clientName) (\(shortID(session.id)))."
                )
            }
            throw error
        }
    }

    func openEventStream(
        serverID: UUID,
        sessionID: String?
    ) async throws -> (sessionID: String, stream: AsyncStream<Data>) {
        let (_, session) = try activeSession(serverID: serverID, sessionID: sessionID)
        session.lastActivityAt = Date()
        return (session.id, session.bridge.openSSEStream())
    }

    func deleteSession(serverID: UUID, sessionID: String?) async throws {
        let (managed, session) = try activeSession(serverID: serverID, sessionID: sessionID)
        terminateAndRemoveSession(
            sessionID: session.id,
            from: managed,
            reason: "Closed client session for \(session.clientName) (\(shortID(session.id)))."
        )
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

        let toolsOutcome = await fetchPaginatedCapability(
            bridge: managed.primaryBridge,
            method: "tools/list",
            resultKey: "tools",
            timeout: .seconds(25),
            parser: MCPTrafficAndSchemaParser.parseToolInfo
        )
        let resourcesOutcome = await fetchPaginatedCapability(
            bridge: managed.primaryBridge,
            method: "resources/list",
            resultKey: "resources",
            timeout: .seconds(10),
            parser: MCPTrafficAndSchemaParser.parseResourceInfo
        )
        let promptsOutcome = await fetchPaginatedCapability(
            bridge: managed.primaryBridge,
            method: "prompts/list",
            resultKey: "prompts",
            timeout: .seconds(10),
            parser: MCPTrafficAndSchemaParser.parsePromptInfo
        )

        let errorMessage = (toolsOutcome.items.isEmpty && resourcesOutcome.items.isEmpty && promptsOutcome.items.isEmpty)
            ? toolsOutcome.errorMessage
            : nil

        return MCPServerCapabilitiesSnapshot(
            serverName: managed.primaryBridge.serverName,
            serverVersion: managed.primaryBridge.serverVersion,
            tools: toolsOutcome.items,
            resources: resourcesOutcome.items,
            prompts: promptsOutcome.items,
            inspectedAt: Date(),
            errorMessage: errorMessage
        )
    }

    func callTool(
        serverID: UUID,
        toolName: String,
        argumentsJSON: [String: Any]
    ) async -> MCPToolCallResult {
        let startedAt = ContinuousClock.now
        let requestMessage: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 0,
            "method": "tools/call",
            "params": [
                "name": toolName,
                "arguments": argumentsJSON,
            ],
        ]
        var metadata = MCPTrafficAndSchemaParser.extractRequestMetadata(from: requestMessage)

        do {
            guard let managed = managedServers[serverID], !managed.isStopping else {
                throw MCPBridgeError.serverNotRunning
            }
            try await managed.primaryBridge.ensureInitialized(timeout: .seconds(25))
            let prepared = try managed.primaryBridge.prepareRequest(requestMessage)
            metadata = prepared.metadata
            let routed = try await managed.primaryBridge.sendPreparedRequest(
                prepared,
                timeout: Self.requestTimeout
            )
            let durationMs = elapsedMilliseconds(since: startedAt)

            recordTrafficEvent(
                serverID: serverID,
                sessionID: "playground",
                clientName: "Playground",
                metadata: metadata,
                routed: routed,
                startedAt: startedAt
            )
            return MCPTrafficAndSchemaParser.parseToolCallResult(
                from: routed.wireData,
                durationMs: durationMs
            )
        } catch {
            let durationMs = elapsedMilliseconds(since: startedAt)
            let message = (error as? MCPBridgeError == .serverNotRunning)
                ? "Server is not running."
                : error.localizedDescription
            recordTrafficError(
                serverID: serverID,
                sessionID: "playground",
                clientName: "Playground",
                metadata: metadata,
                error: error,
                startedAt: startedAt,
                overrideMessage: message
            )
            return MCPToolCallResult(
                isError: true,
                textContent: message,
                rawJSON: "{}",
                durationMs: durationMs,
                executedAt: Date()
            )
        }
    }

    // MARK: - Process Spawning & Exit Handling

    private func launchPrimaryProcess(for server: MCPServerConfig) async {
        let serverID = server.id
        let env = await shellEnvironment.sanitizedProcessEnvironment(merging: server.environment)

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

        let workingDir = resolveWorkingDirectory(server.workingDirectory, serverID: serverID)

        do {
            let (process, bridge) = try spawnManagedProcess(
                serverID: serverID,
                executablePath: resolvedExecutable,
                arguments: server.args,
                environment: env,
                workingDirectory: workingDir,
                logPrefix: nil,
                onExit: { [weak self] exitStatus in
                    self?.handlePrimaryExit(serverID: serverID, exitStatus: exitStatus)
                }
            )

            let startedAt = Date()
            managedServers[serverID] = ManagedServer(
                config: server,
                resolvedExecutable: resolvedExecutable,
                validatedWorkingDirectory: workingDir,
                environment: env,
                primaryProcess: process,
                primaryBridge: bridge
            )
            pendingStarts.removeValue(forKey: serverID)

            emitLog(serverID, stream: .system, message: "Started PID \(process.pid) (\(resolvedExecutable)).")
            onStatusChange?(serverID, .running(pid: process.pid, startedAt: startedAt))
            onSessionsChange?(serverID, [])
        } catch {
            let message = "Failed to launch process: \(error.localizedDescription)"
            emitLog(serverID, stream: .system, message: message)
            onStatusChange?(serverID, .failed(message))
            pendingStarts.removeValue(forKey: serverID)
        }
    }

    private func spawnSessionWorker(
        in managed: ManagedServer,
        sessionID: String,
        clientName: String,
        clientVersion: String?
    ) throws -> SessionWorker {
        try enforceSessionCap(in: managed)

        let serverID = managed.serverID
        let tag = shortID(sessionID)

        let process: StdioProcess
        let bridge: MCPJSONRPCBridge
        do {
            (process, bridge) = try spawnManagedProcess(
                serverID: serverID,
                executablePath: managed.resolvedExecutable,
                arguments: managed.config.args,
                environment: managed.environment,
                workingDirectory: managed.validatedWorkingDirectory,
                logPrefix: "[\(tag)] ",
                onExit: { [weak self] exitStatus in
                    self?.handleSessionExit(
                        serverID: serverID,
                        sessionID: sessionID,
                        exitStatus: exitStatus
                    )
                }
            )
        } catch {
            throw MCPBridgeError.writeFailed("Failed to spawn session process: \(error.localizedDescription)")
        }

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

    /// Spawns a `StdioProcess` wired to a new `MCPJSONRPCBridge` with FIFO MainActor callback delivery.
    private func spawnManagedProcess(
        serverID: UUID,
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        logPrefix: String?,
        onExit: @escaping @MainActor (StdioProcess.ExitStatus) -> Void
    ) throws -> (StdioProcess, MCPJSONRPCBridge) {
        let bridgeBox = BridgeBox()
        let prefix = logPrefix ?? ""

        let process = try StdioProcess(
            executablePath: executablePath,
            arguments: arguments,
            environment: environment,
            workingDirectory: workingDirectory,
            onStdoutLine: { lineData in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        bridgeBox.bridge?.handleStdoutLine(lineData)
                    }
                }
            },
            onStderrLine: { [weak self] line in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.emitLog(serverID, stream: .stderr, message: "\(prefix)\(line)")
                    }
                }
            },
            onExit: { exitStatus in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        onExit(exitStatus)
                    }
                }
            }
        )

        let bridge = MCPJSONRPCBridge(process: process)
        bridge.onNonJSONStdout = { [weak self] text in
            self?.emitLog(serverID, stream: .stdout, message: "\(prefix)\(text)")
        }
        bridgeBox.bridge = bridge
        return (process, bridge)
    }

    private func handlePrimaryExit(serverID: UUID, exitStatus: StdioProcess.ExitStatus) {
        guard let managed = managedServers.removeValue(forKey: serverID) else { return }

        let wasStopping = managed.isStopping
        managed.isStopping = true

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

    // MARK: - Session Management & Idle Reaper

    private func decodeJSONRPCMessages(from body: Data) throws -> ([[String: Any]], isBatch: Bool) {
        let rawJSON: Any
        do {
            rawJSON = try JSONSerialization.jsonObject(with: body, options: [])
        } catch {
            throw MCPBridgeError.invalidJSON(error.localizedDescription)
        }

        if let single = rawJSON as? [String: Any] {
            return ([single], false)
        }
        if let array = rawJSON as? [[String: Any]], !array.isEmpty {
            return (array, true)
        }
        throw MCPBridgeError.invalidJSON("Expected a JSON-RPC object or non-empty array")
    }

    private func resolveOrSpawnSession(
        in managed: ManagedServer,
        messages: [[String: Any]],
        sessionID: String?
    ) throws -> (SessionWorker, spawnedNew: Bool) {
        if let initMessage = messages.first(where: { ($0["method"] as? String) == "initialize" }) {
            let clientInfo = MCPTrafficAndSchemaParser.extractClientInfo(from: initMessage)
            let requestedID = (sessionID?.isEmpty == false) ? sessionID! : UUID().uuidString
            if let existing = managed.sessions[requestedID], !existing.isStopping {
                if let name = clientInfo.name {
                    existing.clientName = name
                    existing.clientVersion = clientInfo.version
                    emitSessionsUpdate(for: managed)
                }
                return (existing, false)
            }
            let spawned = try spawnSessionWorker(
                in: managed,
                sessionID: requestedID,
                clientName: clientInfo.name ?? "MCP Client",
                clientVersion: clientInfo.version
            )
            return (spawned, true)
        }

        guard let provided = sessionID, !provided.isEmpty else {
            throw MCPBridgeError.missingSessionID
        }
        guard let existing = managed.sessions[provided], !existing.isStopping else {
            throw MCPBridgeError.unknownSession
        }
        return (existing, false)
    }

    private func activeSession(
        serverID: UUID,
        sessionID: String?
    ) throws -> (ManagedServer, SessionWorker) {
        guard let managed = managedServers[serverID], !managed.isStopping else {
            throw MCPBridgeError.serverNotRunning
        }
        guard let sessionID, !sessionID.isEmpty else {
            throw MCPBridgeError.missingSessionID
        }
        guard let session = managed.sessions[sessionID], !session.isStopping else {
            throw MCPBridgeError.unknownSession
        }
        return (managed, session)
    }

    private func enforceSessionCap(in managed: ManagedServer) throws {
        guard managed.sessions.count >= Self.maxSessionsPerServer else { return }

        let candidate = managed.sessions.values
            .filter { !$0.isStopping && !$0.bridge.hasActiveSSEStreams && !$0.bridge.hasPendingRequests }
            .min(by: { $0.lastActivityAt < $1.lastActivityAt })

        guard let victim = candidate else {
            throw MCPBridgeError.writeFailed(
                "Maximum concurrent client sessions (\(Self.maxSessionsPerServer)) reached for \(managed.config.name)."
            )
        }

        terminateAndRemoveSession(
            sessionID: victim.id,
            from: managed,
            reason: "Evicted oldest idle session for \(victim.clientName) (\(shortID(victim.id))) to stay within \(Self.maxSessionsPerServer) session limit."
        )
    }

    private func terminateAndRemoveSession(
        sessionID: String,
        from managed: ManagedServer,
        reason: String
    ) {
        guard let session = managed.sessions.removeValue(forKey: sessionID) else { return }
        session.isStopping = true
        session.bridge.close()
        session.process.terminate()
        emitLog(managed.serverID, stream: .system, message: reason)
        emitSessionsUpdate(for: managed)
    }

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
                guard !session.bridge.hasActiveSSEStreams,
                      !session.bridge.hasPendingRequests,
                      now.timeIntervalSince(session.lastActivityAt) >= Self.sessionIdleTimeout else {
                    return nil
                }
                return session.id
            }

            for sessionID in expiredIDs {
                guard let session = managed.sessions[sessionID] else { continue }
                terminateAndRemoveSession(
                    sessionID: sessionID,
                    from: managed,
                    reason: "Reaped idle session for \(session.clientName) (\(shortID(session.id)))."
                )
            }
        }
    }

    // MARK: - Pagination, Traffic & Helpers

    private func fetchPaginatedCapability<Item>(
        bridge: MCPJSONRPCBridge,
        method: String,
        resultKey: String,
        timeout: Duration,
        parser: ([String: Any]) -> Item?
    ) async -> (items: [Item], errorMessage: String?) {
        var collected: [Item] = []
        var cursor: String?
        var seenCursors: Set<String> = []

        for _ in 0..<Self.maxPaginationPages {
            let params: [String: Any] = cursor.map { ["cursor": $0] } ?? [:]
            do {
                let response = try await bridge.sendInternalRequest(
                    method: method,
                    params: params,
                    timeout: timeout
                )
                if MCPTrafficAndSchemaParser.isMethodNotFoundError(in: response) {
                    return (collected, nil)
                }
                if let errorMessage = MCPTrafficAndSchemaParser.extractJSONRPCErrorMessage(from: response) {
                    return (collected, errorMessage)
                }
                guard let result = response["result"] as? [String: Any] else { break }
                if let rawItems = result[resultKey] as? [[String: Any]] {
                    collected.append(contentsOf: rawItems.compactMap(parser))
                }
                guard let nextCursor = result["nextCursor"] as? String,
                      !nextCursor.isEmpty,
                      seenCursors.insert(nextCursor).inserted else {
                    break
                }
                cursor = nextCursor
            } catch {
                return (collected, error.localizedDescription)
            }
        }
        return (collected, nil)
    }

    private func recordTrafficEvent(
        serverID: UUID,
        sessionID: String,
        clientName: String,
        metadata: MCPTrafficAndSchemaParser.RequestMetadata,
        routed: JSONRPCWire.RoutedResponse,
        startedAt: ContinuousClock.Instant
    ) {
        let event = MCPTrafficAndSchemaParser.makeTrafficEvent(
            serverID: serverID,
            sessionID: sessionID,
            clientName: clientName,
            metadata: metadata,
            responseData: routed.wireData,
            rpcErrorMessage: routed.rpcErrorMessage,
            toolReturnedError: routed.toolReturnedError,
            statusCode: 200,
            durationMs: elapsedMilliseconds(since: startedAt)
        )
        onTrafficEvent?(serverID, event)
    }

    private func recordTrafficError(
        serverID: UUID,
        sessionID: String,
        clientName: String,
        metadata: MCPTrafficAndSchemaParser.RequestMetadata,
        error: Error,
        startedAt: ContinuousClock.Instant,
        overrideMessage: String? = nil
    ) {
        let event = MCPTrafficAndSchemaParser.makeTrafficEvent(
            serverID: serverID,
            sessionID: sessionID,
            clientName: clientName,
            metadata: metadata,
            responseData: nil,
            rpcErrorMessage: nil,
            toolReturnedError: false,
            statusCode: statusCode(for: error),
            durationMs: elapsedMilliseconds(since: startedAt),
            forcedErrorMessage: overrideMessage ?? error.localizedDescription
        )
        onTrafficEvent?(serverID, event)
    }

    private func resolveWorkingDirectory(_ configured: String?, serverID: UUID) -> String? {
        guard let configured else { return nil }
        let trimmed = configured.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let expanded = (trimmed as NSString).expandingTildeInPath
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: expanded, isDirectory: &isDirectory),
           isDirectory.boolValue {
            return expanded
        }

        emitLog(
            serverID,
            stream: .system,
            message: "Working directory '\(expanded)' does not exist; using default working directory."
        )
        return nil
    }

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
