import Darwin
import Foundation

/// Errors produced when bridging Streamable HTTP requests to a managed stdio MCP process.
enum MCPBridgeError: Error, Sendable {
    case serverNotRunning
    case invalidJSON(String)
    case missingSessionID
    case unknownSession
    case processExited
    case writeFailed(String)
    case timeout
}

/// Outcome of handling an incoming `POST /mcp/<slug>` JSON-RPC payload.
enum MCPPostResult: Sendable {
    case accepted(sessionID: String)
    case responses(sessionID: String, payloads: [Data], isBatch: Bool)
}

/// Supervises configured stdio MCP child processes and bridges JSON-RPC messages and sessions directly over stdin/stdout.
@MainActor
final class MCPProcessManager {
    private static let requestTimeout: Duration = .seconds(300)

    private enum JSONRPCID: Sendable {
        case int(Int64)
        case double(Double)
        case string(String)

        init?(raw: Any) {
            if let string = raw as? String {
                self = .string(string)
            } else if let number = raw as? NSNumber {
                if CFGetTypeID(number) == CFBooleanGetTypeID() {
                    return nil
                }
                let doubleVal = number.doubleValue
                let intVal = number.int64Value
                if Double(intVal) == doubleVal {
                    self = .int(intVal)
                } else {
                    self = .double(doubleVal)
                }
            } else {
                return nil
            }
        }

        var jsonValue: Any {
            switch self {
            case .int(let value): value
            case .double(let value): value
            case .string(let value): value
            }
        }
    }

    private final class PendingRequest {
        let sessionID: String
        let originalID: JSONRPCID
        let continuation: CheckedContinuation<Data, Error>
        var timeoutTask: Task<Void, Never>?

        init(
            sessionID: String,
            originalID: JSONRPCID,
            continuation: CheckedContinuation<Data, Error>
        ) {
            self.sessionID = sessionID
            self.originalID = originalID
            self.continuation = continuation
        }
    }

    private final class ManagedProcess {
        let serverID: UUID
        let generation: UInt64
        let process: Process
        let stdinPipe: Pipe
        let stdoutPipe: Pipe
        let stderrPipe: Pipe
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
        var stoppingIntentionally = false
        var killFallbackTask: Task<Void, Never>?

        var nextRequestID: Int64 = 1
        var sessions: [String: MCPClientSession] = [:]
        var hasInitializedStdio = false
        var initializedByInspector = false
        var cachedInitializeResult: [String: Any]?
        var serverInfoName: String?
        var serverInfoVersion: String?
        var pendingRequests: [Int64: PendingRequest] = [:]
        var sseStreams: [UUID: (sessionID: String, continuation: AsyncStream<Data>.Continuation)] = [:]

        init(
            serverID: UUID,
            generation: UInt64,
            process: Process,
            stdinPipe: Pipe,
            stdoutPipe: Pipe,
            stderrPipe: Pipe
        ) {
            self.serverID = serverID
            self.generation = generation
            self.process = process
            self.stdinPipe = stdinPipe
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
        }
    }

    private static let internalSessionID = "__warplet_bridge_internal__"
    private static let inspectTimeout: Duration = .seconds(15)

    private let shell: ShellEnvironment
    private var processes: [UUID: ManagedProcess] = [:]
    private var generations: [UUID: UInt64] = [:]

    var onLog: ((UUID, LogEntry) -> Void)?
    var onStatusChange: ((UUID, ServerStatus) -> Void)?
    var onSessionsChange: ((UUID, [MCPClientSession]) -> Void)?
    var onTrafficEvent: ((UUID, MCPTrafficEvent) -> Void)?
    var onUnexpectedCrash: ((UUID, String) -> Void)?

    init(shell: ShellEnvironment) {
        self.shell = shell
    }

    func warmShellEnvironment() async {
        _ = await shell.environment()
    }

    func resolveExecutable(_ command: String) async -> ExecutableLookup {
        await shell.resolveExecutable(command)
    }

    // MARK: - Process Lifecycle

    func start(server: MCPServerConfig, bridgePort: Int) async {
        let generation = nextGeneration(for: server.id)

        if let existing = processes.removeValue(forKey: server.id) {
            existing.stoppingIntentionally = true
            failAllActiveWork(for: existing, error: .processExited)
            detachPipes(existing)
            terminate(existing)
        }

        let trimmedCommand = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else {
            onLog?(server.id, LogEntry(stream: .system, message: "Cannot start: command is empty."))
            onStatusChange?(server.id, .failed("Command is empty"))
            return
        }

        onStatusChange?(server.id, .starting)

        var environment = await shell.environment()
        guard generations[server.id] == generation else { return }

        for (key, value) in server.environment where !key.isEmpty {
            environment[key] = value
        }

        let lookup = await shell.resolveExecutable(trimmedCommand, extraPATH: environment["PATH"])
        guard generations[server.id] == generation else { return }

        guard case .found(let resolvedExecutable) = lookup else {
            onLog?(
                server.id,
                LogEntry(stream: .system, message: "Executable '\(trimmedCommand)' was not found on PATH.")
            )
            onStatusChange?(server.id, .failed("\(trimmedCommand) not found"))
            return
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolvedExecutable)
        process.arguments = server.args
        process.environment = environment

        if let cwd = server.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let expanded = (cwd as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                process.currentDirectoryURL = URL(fileURLWithPath: expanded)
            } else {
                onLog?(server.id, LogEntry(stream: .system, message: "Working directory not found (\(expanded)); using default."))
            }
        }

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let managed = ManagedProcess(
            serverID: server.id,
            generation: generation,
            process: process,
            stdinPipe: stdinPipe,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe
        )

        onLog?(server.id, LogEntry(stream: .system, message: "Starting: \(server.commandLineDisplay)"))

        attachLineReader(handle: stdoutPipe.fileHandleForReading, serverID: server.id, generation: generation, stream: .stdout)
        attachLineReader(handle: stderrPipe.fileHandleForReading, serverID: server.id, generation: generation, stream: .stderr)

        let serverID = server.id
        process.terminationHandler = { [weak self] terminated in
            let status = terminated.terminationStatus
            let reason = terminated.terminationReason
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleTermination(
                        serverID: serverID,
                        generation: generation,
                        terminationStatus: status,
                        reason: reason
                    )
                }
            }
        }

        processes[server.id] = managed

        do {
            try process.run()
        } catch {
            detachPipes(managed)
            if processes[server.id] === managed {
                processes.removeValue(forKey: server.id)
            }
            let message = "Failed to launch process: \(error.localizedDescription)"
            onLog?(server.id, LogEntry(stream: .system, message: message))
            onStatusChange?(server.id, .failed(message))
            return
        }

        let pid = process.processIdentifier
        let startedAt = Date()
        onLog?(
            server.id,
            LogEntry(stream: .system, message: "Running (PID \(pid)) at \(server.endpointURL(port: bridgePort))")
        )
        onStatusChange?(server.id, .running(pid: pid, startedAt: startedAt))
        onSessionsChange?(server.id, [])
    }

    func stop(serverID: UUID) {
        guard let managed = processes[serverID] else {
            // Cancel any in-flight start waiting on shell environment hydration.
            _ = nextGeneration(for: serverID)
            onStatusChange?(serverID, .stopped)
            return
        }
        guard !managed.stoppingIntentionally else { return }

        managed.stoppingIntentionally = true
        failAllActiveWork(for: managed, error: .processExited)
        try? managed.stdinPipe.fileHandleForWriting.close()

        onStatusChange?(serverID, .stopping)
        onLog?(serverID, LogEntry(stream: .system, message: "Stopping process (PID \(managed.process.processIdentifier))..."))
        terminate(managed)
    }

    /// Synchronously stops all running child process trees (used on app termination).
    func stopAllSynchronously() {
        let active = Array(processes.values)
        processes.removeAll()

        for item in active {
            item.stoppingIntentionally = true
            item.killFallbackTask?.cancel()
            failAllActiveWork(for: item, error: .processExited)
            detachPipes(item)
            Self.kill(tree: item.process.processIdentifier, signal: SIGTERM)
        }

        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline && active.contains(where: { $0.process.isRunning }) {
            usleep(50_000)
        }

        for item in active where item.process.isRunning {
            Self.kill(tree: item.process.processIdentifier, signal: SIGKILL)
        }
    }

    // MARK: - Streamable HTTP ↔ stdio Bridge

    func handlePost(serverID: UUID, body: Data, sessionID: String?) async throws -> MCPPostResult {
        guard let managed = processes[serverID], managed.process.isRunning else {
            throw MCPBridgeError.serverNotRunning
        }

        let parsed: Any
        do {
            parsed = try JSONSerialization.jsonObject(with: body)
        } catch {
            throw MCPBridgeError.invalidJSON(error.localizedDescription)
        }

        let messages: [[String: Any]]
        let isBatch: Bool
        if let single = parsed as? [String: Any] {
            messages = [single]
            isBatch = false
        } else if let batch = parsed as? [[String: Any]], !batch.isEmpty {
            messages = batch
            isBatch = true
        } else {
            throw MCPBridgeError.invalidJSON("Expected a JSON-RPC object or non-empty array")
        }

        let initMessage = messages.first { ($0["method"] as? String) == "initialize" }
        let effectiveSessionID: String
        let createdSession: Bool

        if let sessionID, !sessionID.isEmpty {
            guard var existingSession = managed.sessions[sessionID] else {
                throw MCPBridgeError.unknownSession
            }
            existingSession.lastActivityAt = Date()
            if let initMessage {
                let info = Self.extractClientInfo(from: initMessage)
                if let name = info.name {
                    existingSession = MCPClientSession(
                        id: sessionID,
                        clientName: name,
                        clientVersion: info.version,
                        connectedAt: existingSession.connectedAt,
                        lastActivityAt: Date()
                    )
                }
            }
            managed.sessions[sessionID] = existingSession
            effectiveSessionID = sessionID
            createdSession = false
        } else if let initMessage {
            let newID = UUID().uuidString.lowercased()
            let info = Self.extractClientInfo(from: initMessage)
            let now = Date()
            let session = MCPClientSession(
                id: newID,
                clientName: info.name ?? "MCP Client",
                clientVersion: info.version,
                connectedAt: now,
                lastActivityAt: now
            )
            managed.sessions[newID] = session
            effectiveSessionID = newID
            createdSession = true
            onSessionsChange?(serverID, Array(managed.sessions.values))
        } else {
            throw MCPBridgeError.missingSessionID
        }

        let clientName = managed.sessions[effectiveSessionID]?.clientName ?? "MCP Client"

        var requestEntries: [(index: Int, message: [String: Any])] = []
        for (index, message) in messages.enumerated() {
            if isJSONRPCRequest(message) {
                requestEntries.append((index: index, message: message))
            } else {
                try writeJSONLine(message, to: managed)
                if let method = message["method"] as? String {
                    let event = Self.makeTrafficEvent(
                        serverID: serverID,
                        sessionID: effectiveSessionID,
                        clientName: clientName,
                        requestObject: message,
                        responseData: nil,
                        statusCode: 202,
                        durationMs: 0,
                        forcedErrorMessage: nil
                    )
                    if method != "notifications/initialized" {
                        onTrafficEvent?(serverID, event)
                    }
                }
            }
        }

        if requestEntries.isEmpty {
            return .accepted(sessionID: effectiveSessionID)
        }

        let generation = managed.generation
        let preparedEntries: [(index: Int, prepared: PreparedRequest)]
        do {
            preparedEntries = try requestEntries.map { entry in
                (entry.index, try prepareRequest(entry.message, on: managed))
            }
        } catch {
            if createdSession {
                managed.sessions.removeValue(forKey: effectiveSessionID)
                onSessionsChange?(serverID, Array(managed.sessions.values))
            }
            throw error
        }

        do {
            let orderedPayloads = try await executePreparedRequests(
                preparedEntries,
                serverID: serverID,
                generation: generation,
                sessionID: effectiveSessionID,
                clientName: clientName
            )
            return .responses(sessionID: effectiveSessionID, payloads: orderedPayloads, isBatch: isBatch)
        } catch {
            if createdSession {
                managed.sessions.removeValue(forKey: effectiveSessionID)
                onSessionsChange?(serverID, Array(managed.sessions.values))
            }
            throw error
        }
    }

    private func executePreparedRequests(
        _ preparedEntries: [(index: Int, prepared: PreparedRequest)],
        serverID: UUID,
        generation: UInt64,
        sessionID: String,
        clientName: String
    ) async throws -> [Data] {
        if preparedEntries.count == 1, let single = preparedEntries.first {
            let payload = try await executeSingleRequestWithTraffic(
                prepared: single.prepared,
                serverID: serverID,
                generation: generation,
                sessionID: sessionID,
                clientName: clientName
            )
            return [payload]
        }

        var responsesByIndex: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for entry in preparedEntries {
                let prepared = entry.prepared
                let index = entry.index
                group.addTask {
                    let response = try await self.executeSingleRequestWithTraffic(
                        prepared: prepared,
                        serverID: serverID,
                        generation: generation,
                        sessionID: sessionID,
                        clientName: clientName
                    )
                    return (index, response)
                }
            }
            for try await (index, payload) in group {
                responsesByIndex[index] = payload
            }
        }
        return preparedEntries.compactMap { responsesByIndex[$0.index] }
    }

    private func executeSingleRequestWithTraffic(
        prepared: PreparedRequest,
        serverID: UUID,
        generation: UInt64,
        sessionID: String,
        clientName: String
    ) async throws -> Data {
        let clock = ContinuousClock()
        let start = clock.now
        let method = prepared.metadata.method

        do {
            var responseData = try await awaitPreparedRequest(
                prepared,
                serverID: serverID,
                generation: generation,
                sessionID: sessionID
            )

            // Cache initialize result, or fall back to cached initialize if a strict stdio server
            // rejects a second initialize after Warplet Bridge's internal inspector ran first.
            if method == "initialize",
               let managed = processes[serverID],
               managed.generation == generation,
               let parsedResponse = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] {
                if let result = parsedResponse["result"] as? [String: Any] {
                    managed.hasInitializedStdio = true
                    managed.cachedInitializeResult = result
                    Self.captureServerInfo(from: result, into: managed)
                } else if parsedResponse["error"] != nil,
                          managed.initializedByInspector,
                          let cachedResult = managed.cachedInitializeResult {
                    let synthesized: [String: Any] = [
                        "jsonrpc": "2.0",
                        "id": prepared.originalID.jsonValue,
                        "result": cachedResult,
                    ]
                    if let synthesizedData = try? JSONSerialization.data(withJSONObject: synthesized) {
                        responseData = synthesizedData
                    }
                }
            }

            let elapsed = start.duration(to: clock.now)
            let durationMs = Self.milliseconds(from: elapsed)
            let event = Self.makeTrafficEvent(
                serverID: serverID,
                sessionID: sessionID,
                clientName: clientName,
                metadata: prepared.metadata,
                responseData: responseData,
                statusCode: 200,
                durationMs: durationMs,
                forcedErrorMessage: nil
            )
            onTrafficEvent?(serverID, event)
            return responseData
        } catch {
            let elapsed = start.duration(to: clock.now)
            let durationMs = Self.milliseconds(from: elapsed)
            let event = Self.makeTrafficEvent(
                serverID: serverID,
                sessionID: sessionID,
                clientName: clientName,
                metadata: prepared.metadata,
                responseData: nil,
                statusCode: 502,
                durationMs: durationMs,
                forcedErrorMessage: error.localizedDescription
            )
            onTrafficEvent?(serverID, event)
            throw error
        }
    }

    func openEventStream(serverID: UUID, sessionID: String?) throws -> (sessionID: String, stream: AsyncStream<Data>) {
        guard let managed = processes[serverID], managed.process.isRunning else {
            throw MCPBridgeError.serverNotRunning
        }
        guard let sessionID, !sessionID.isEmpty else {
            throw MCPBridgeError.missingSessionID
        }
        guard managed.sessions[sessionID] != nil else {
            throw MCPBridgeError.unknownSession
        }

        let streamID = UUID()
        let generation = managed.generation
        let stream = AsyncStream<Data> { continuation in
            managed.sseStreams[streamID] = (sessionID: sessionID, continuation: continuation)
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          let current = self.processes[serverID],
                          current.generation == generation else {
                        return
                    }
                    current.sseStreams.removeValue(forKey: streamID)
                }
            }
        }
        return (sessionID, stream)
    }

    func deleteSession(serverID: UUID, sessionID: String?) throws {
        guard let managed = processes[serverID], managed.process.isRunning else {
            throw MCPBridgeError.serverNotRunning
        }
        guard let sessionID, !sessionID.isEmpty else {
            throw MCPBridgeError.missingSessionID
        }
        guard managed.sessions.removeValue(forKey: sessionID) != nil else {
            throw MCPBridgeError.unknownSession
        }
        onSessionsChange?(serverID, Array(managed.sessions.values))

        let matchingStreams = managed.sseStreams.filter { $0.value.sessionID == sessionID }.map(\.key)
        for streamID in matchingStreams {
            managed.sseStreams.removeValue(forKey: streamID)?.continuation.finish()
        }

        let matchingRequests = managed.pendingRequests.filter { $0.value.sessionID == sessionID }.map(\.key)
        for requestID in matchingRequests {
            if let pending = managed.pendingRequests.removeValue(forKey: requestID) {
                pending.timeoutTask?.cancel()
                pending.continuation.resume(throwing: MCPBridgeError.unknownSession)
            }
        }
    }

    // MARK: - Built-in MCP Introspection & Playground

    /// Queries a running MCP server for its tools, resources, and prompts without creating an external client session.
    func inspectCapabilities(serverID: UUID) async -> MCPServerCapabilitiesSnapshot {
        guard let managed = processes[serverID], managed.process.isRunning else {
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

        let generation = managed.generation

        do {
            try await ensureStdioInitialized(serverID: serverID, generation: generation)
        } catch {
            return MCPServerCapabilitiesSnapshot(
                serverName: managed.serverInfoName,
                serverVersion: managed.serverInfoVersion,
                tools: [],
                resources: [],
                prompts: [],
                inspectedAt: Date(),
                errorMessage: "Initialize failed: \(error.localizedDescription)"
            )
        }

        var tools: [MCPToolInfo] = []
        var resources: [MCPResourceInfo] = []
        var prompts: [MCPPromptInfo] = []
        var firstError: String?

        // 1. tools/list (with optional cursor pagination)
        do {
            var cursor: String?
            for _ in 0..<10 {
                var params: [String: Any] = [:]
                if let cursor { params["cursor"] = cursor }
                let response = try await sendInternalRequest(
                    serverID: serverID,
                    generation: generation,
                    method: "tools/list",
                    params: params,
                    timeout: Self.inspectTimeout
                )
                if let result = response["result"] as? [String: Any],
                   let rawTools = result["tools"] as? [[String: Any]] {
                    tools.append(contentsOf: rawTools.compactMap(Self.parseToolInfo(from:)))
                    if let next = result["nextCursor"] as? String, !next.isEmpty {
                        cursor = next
                    } else {
                        break
                    }
                } else if let err = Self.extractJSONRPCErrorMessage(from: response) {
                    if !Self.isMethodNotFoundError(response) {
                        firstError = err
                    }
                    break
                } else {
                    break
                }
            }
        } catch {
            firstError = error.localizedDescription
        }

        // 2. resources/list (optional capability)
        if let response = try? await sendInternalRequest(
            serverID: serverID,
            generation: generation,
            method: "resources/list",
            params: [:],
            timeout: .seconds(8)
        ),
           let result = response["result"] as? [String: Any],
           let rawResources = result["resources"] as? [[String: Any]] {
            resources = rawResources.compactMap(Self.parseResourceInfo(from:))
        }

        // 3. prompts/list (optional capability)
        if let response = try? await sendInternalRequest(
            serverID: serverID,
            generation: generation,
            method: "prompts/list",
            params: [:],
            timeout: .seconds(8)
        ),
           let result = response["result"] as? [String: Any],
           let rawPrompts = result["prompts"] as? [[String: Any]] {
            prompts = rawPrompts.compactMap(Self.parsePromptInfo(from:))
        }

        let currentManaged = processes[serverID]
        return MCPServerCapabilitiesSnapshot(
            serverName: currentManaged?.serverInfoName,
            serverVersion: currentManaged?.serverInfoVersion,
            tools: tools,
            resources: resources,
            prompts: prompts,
            inspectedAt: Date(),
            errorMessage: tools.isEmpty && resources.isEmpty && prompts.isEmpty ? firstError : nil
        )
    }

    /// Invokes a tool directly from the built-in MCP playground and records the call in the live traffic feed.
    func callTool(serverID: UUID, toolName: String, argumentsJSON: String) async throws -> MCPToolCallResult {
        guard let managed = processes[serverID], managed.process.isRunning else {
            throw MCPBridgeError.serverNotRunning
        }

        let trimmedArgs = argumentsJSON.trimmingCharacters(in: .whitespacesAndNewlines)
        let argumentsObject: [String: Any]
        if trimmedArgs.isEmpty || trimmedArgs == "{}" {
            argumentsObject = [:]
        } else {
            guard let data = trimmedArgs.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw MCPBridgeError.invalidJSON("Arguments must be a valid JSON object.")
            }
            argumentsObject = parsed
        }

        let generation = managed.generation
        try await ensureStdioInitialized(serverID: serverID, generation: generation)

        let requestObject: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/call",
            "params": [
                "name": toolName,
                "arguments": argumentsObject,
            ],
        ]

        let clock = ContinuousClock()
        let start = clock.now
        let prepared = try prepareRequest(requestObject, on: managed)

        do {
            let responseData = try await awaitPreparedRequest(
                prepared,
                serverID: serverID,
                generation: generation,
                sessionID: Self.internalSessionID,
                timeout: Self.requestTimeout
            )
            let durationMs = Self.milliseconds(from: start.duration(to: clock.now))
            let event = Self.makeTrafficEvent(
                serverID: serverID,
                sessionID: Self.internalSessionID,
                clientName: "Playground",
                requestObject: requestObject,
                responseData: responseData,
                statusCode: 200,
                durationMs: durationMs,
                forcedErrorMessage: nil
            )
            onTrafficEvent?(serverID, event)

            return Self.parseToolCallResult(from: responseData, durationMs: durationMs)
        } catch {
            let durationMs = Self.milliseconds(from: start.duration(to: clock.now))
            let event = Self.makeTrafficEvent(
                serverID: serverID,
                sessionID: Self.internalSessionID,
                clientName: "Playground",
                requestObject: requestObject,
                responseData: nil,
                statusCode: 502,
                durationMs: durationMs,
                forcedErrorMessage: error.localizedDescription
            )
            onTrafficEvent?(serverID, event)
            throw error
        }
    }

    private func ensureStdioInitialized(serverID: UUID, generation: UInt64) async throws {
        guard let managed = processes[serverID],
              managed.generation == generation,
              managed.process.isRunning else {
            throw MCPBridgeError.serverNotRunning
        }

        if managed.hasInitializedStdio {
            return
        }

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let initResponse = try await sendInternalRequest(
            serverID: serverID,
            generation: generation,
            method: "initialize",
            params: [
                "protocolVersion": "2025-03-26",
                "capabilities": [String: Any](),
                "clientInfo": [
                    "name": "Warplet Bridge",
                    "version": version,
                ],
            ],
            timeout: Self.inspectTimeout
        )

        guard let current = processes[serverID], current.generation == generation else {
            throw MCPBridgeError.processExited
        }

        if let result = initResponse["result"] as? [String: Any] {
            current.hasInitializedStdio = true
            current.initializedByInspector = true
            current.cachedInitializeResult = result
            Self.captureServerInfo(from: result, into: current)
            try? writeJSONLine(
                [
                    "jsonrpc": "2.0",
                    "method": "notifications/initialized",
                ],
                to: current
            )
        } else if let message = Self.extractJSONRPCErrorMessage(from: initResponse) {
            throw MCPBridgeError.invalidJSON(message)
        }
    }

    private func sendInternalRequest(
        serverID: UUID,
        generation: UInt64,
        method: String,
        params: [String: Any],
        timeout: Duration
    ) async throws -> [String: Any] {
        guard let managed = processes[serverID],
              managed.generation == generation,
              managed.process.isRunning else {
            throw MCPBridgeError.serverNotRunning
        }

        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": method,
            "params": params,
        ]
        let prepared = try prepareRequest(message, on: managed)
        let responseData = try await awaitPreparedRequest(
            prepared,
            serverID: serverID,
            generation: generation,
            sessionID: Self.internalSessionID,
            timeout: timeout
        )
        guard let parsed = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            throw MCPBridgeError.invalidJSON("Server returned non-object JSON response.")
        }
        return parsed
    }

    // MARK: - JSON-RPC Helpers

    private struct TrafficRequestMetadata: Sendable {
        let method: String
        let toolName: String?
        let argumentsSummary: String?
        let requestJSON: String
    }

    private struct PreparedRequest: Sendable {
        let internalID: Int64
        let originalID: JSONRPCID
        let lineData: Data
        let metadata: TrafficRequestMetadata
    }

    private func isJSONRPCRequest(_ message: [String: Any]) -> Bool {
        guard message["method"] is String,
              let rawID = message["id"],
              JSONRPCID(raw: rawID) != nil else {
            return false
        }
        return true
    }

    private func prepareRequest(_ message: [String: Any], on managed: ManagedProcess) throws -> PreparedRequest {
        guard let rawID = message["id"],
              let originalID = JSONRPCID(raw: rawID) else {
            throw MCPBridgeError.invalidJSON("Invalid or missing request id")
        }
        let internalID = managed.nextRequestID
        managed.nextRequestID += 1

        var rewritten = message
        rewritten["id"] = internalID
        let lineData = try serializeJSONLine(rewritten)
        let metadata = Self.extractTrafficMetadata(from: message)
        return PreparedRequest(
            internalID: internalID,
            originalID: originalID,
            lineData: lineData,
            metadata: metadata
        )
    }

    private func awaitPreparedRequest(
        _ prepared: PreparedRequest,
        serverID: UUID,
        generation: UInt64,
        sessionID: String,
        timeout: Duration = MCPProcessManager.requestTimeout
    ) async throws -> Data {
        let internalID = prepared.internalID

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard let managed = processes[serverID],
                      managed.generation == generation,
                      managed.process.isRunning else {
                    continuation.resume(throwing: MCPBridgeError.processExited)
                    return
                }

                let pending = PendingRequest(
                    sessionID: sessionID,
                    originalID: prepared.originalID,
                    continuation: continuation
                )
                managed.pendingRequests[internalID] = pending

                do {
                    try managed.stdinPipe.fileHandleForWriting.write(contentsOf: prepared.lineData)
                } catch {
                    managed.pendingRequests.removeValue(forKey: internalID)
                    continuation.resume(throwing: MCPBridgeError.writeFailed(error.localizedDescription))
                    return
                }

                pending.timeoutTask = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled,
                          let self,
                          let current = self.processes[serverID],
                          current.generation == generation,
                          let expired = current.pendingRequests.removeValue(forKey: internalID) else {
                        return
                    }
                    expired.continuation.resume(throwing: MCPBridgeError.timeout)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self,
                      let current = self.processes[serverID],
                      current.generation == generation,
                      let cancelled = current.pendingRequests.removeValue(forKey: internalID) else {
                    return
                }
                cancelled.timeoutTask?.cancel()
                cancelled.continuation.resume(throwing: CancellationError())
            }
        }
    }

    private func writeJSONLine(_ message: [String: Any], to managed: ManagedProcess) throws {
        let data = try serializeJSONLine(message)
        do {
            try managed.stdinPipe.fileHandleForWriting.write(contentsOf: data)
        } catch {
            throw MCPBridgeError.writeFailed(error.localizedDescription)
        }
    }

    private func serializeJSONLine(_ object: [String: Any]) throws -> Data {
        var data: Data
        do {
            data = try JSONSerialization.data(withJSONObject: object)
        } catch {
            throw MCPBridgeError.invalidJSON(error.localizedDescription)
        }
        data.append(0x0A)
        return data
    }

    private func handleStdoutLine(_ line: String, managed: ManagedProcess) {
        let lineData = Data(line.utf8)
        guard let parsed = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            onLog?(managed.serverID, LogEntry(stream: .stdout, message: line))
            return
        }

        // JSON-RPC response: has an id and no method.
        if parsed["method"] == nil,
           let rawID = parsed["id"],
           !(rawID is NSNull),
           let internalID = (rawID as? NSNumber)?.int64Value,
           let pending = managed.pendingRequests.removeValue(forKey: internalID) {
            pending.timeoutTask?.cancel()
            var restored = parsed
            restored["id"] = pending.originalID.jsonValue
            do {
                let responseData = try JSONSerialization.data(withJSONObject: restored)
                pending.continuation.resume(returning: responseData)
            } catch {
                pending.continuation.resume(throwing: MCPBridgeError.invalidJSON(error.localizedDescription))
            }
            return
        }

        // Server-initiated notification or request: broadcast to open SSE streams.
        if parsed["method"] is String {
            for entry in managed.sseStreams.values {
                entry.continuation.yield(lineData)
            }
            return
        }

        onLog?(managed.serverID, LogEntry(stream: .stdout, message: line))
    }

    private func failAllActiveWork(for managed: ManagedProcess, error: MCPBridgeError) {
        let pending = Array(managed.pendingRequests.values)
        managed.pendingRequests.removeAll()
        for entry in pending {
            entry.timeoutTask?.cancel()
            entry.continuation.resume(throwing: error)
        }

        let streams = Array(managed.sseStreams.values)
        managed.sseStreams.removeAll()
        for entry in streams {
            entry.continuation.finish()
        }

        if !managed.sessions.isEmpty {
            managed.sessions.removeAll()
            onSessionsChange?(managed.serverID, [])
        }
    }

    // MARK: - Introspection & Traffic Parsing Helpers

    private static func extractClientInfo(from message: [String: Any]) -> (name: String?, version: String?) {
        guard let params = message["params"] as? [String: Any],
              let clientInfo = params["clientInfo"] as? [String: Any] else {
            return (nil, nil)
        }
        let rawName = (clientInfo["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVersion = (clientInfo["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = (rawName?.isEmpty == false) ? rawName : nil
        let version = (rawVersion?.isEmpty == false) ? rawVersion : nil
        return (name, version)
    }

    private static func captureServerInfo(from result: [String: Any], into managed: ManagedProcess) {
        guard let serverInfo = result["serverInfo"] as? [String: Any] else { return }
        if let name = serverInfo["name"] as? String, !name.isEmpty {
            managed.serverInfoName = name
        }
        if let version = serverInfo["version"] as? String, !version.isEmpty {
            managed.serverInfoVersion = version
        }
    }

    private static func milliseconds(from duration: Duration) -> Int {
        let comps = duration.components
        let msFromSeconds = comps.seconds * 1_000
        let msFromAttoseconds = comps.attoseconds / 1_000_000_000_000_000
        return max(0, Int(msFromSeconds + msFromAttoseconds))
    }

    private static func prettyJSONString(from object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private static func prettyJSONString(from data: Data) -> String {
        if let object = try? JSONSerialization.jsonObject(with: data) {
            return prettyJSONString(from: object)
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func extractTrafficMetadata(from requestObject: [String: Any]) -> TrafficRequestMetadata {
        let method = requestObject["method"] as? String ?? "unknown"
        let params = requestObject["params"] as? [String: Any]

        let toolName: String?
        let argumentsSummary: String?
        if method == "tools/call", let params {
            toolName = params["name"] as? String
            if let args = params["arguments"] as? [String: Any], !args.isEmpty {
                argumentsSummary = summarizeArguments(args)
            } else {
                argumentsSummary = nil
            }
        } else if method == "resources/read", let uri = params?["uri"] as? String {
            toolName = nil
            argumentsSummary = uri
        } else if method == "prompts/get", let name = params?["name"] as? String {
            toolName = name
            argumentsSummary = nil
        } else {
            toolName = nil
            argumentsSummary = nil
        }

        return TrafficRequestMetadata(
            method: method,
            toolName: toolName,
            argumentsSummary: argumentsSummary,
            requestJSON: prettyJSONString(from: requestObject)
        )
    }

    private static func makeTrafficEvent(
        serverID: UUID,
        sessionID: String,
        clientName: String,
        requestObject: [String: Any],
        responseData: Data?,
        statusCode: Int,
        durationMs: Int,
        forcedErrorMessage: String?
    ) -> MCPTrafficEvent {
        makeTrafficEvent(
            serverID: serverID,
            sessionID: sessionID,
            clientName: clientName,
            metadata: extractTrafficMetadata(from: requestObject),
            responseData: responseData,
            statusCode: statusCode,
            durationMs: durationMs,
            forcedErrorMessage: forcedErrorMessage
        )
    }

    private static func makeTrafficEvent(
        serverID: UUID,
        sessionID: String,
        clientName: String,
        metadata: TrafficRequestMetadata,
        responseData: Data?,
        statusCode: Int,
        durationMs: Int,
        forcedErrorMessage: String?
    ) -> MCPTrafficEvent {
        let responseJSON = responseData.map(prettyJSONString(from:))

        var isError = forcedErrorMessage != nil
        var errorMessage = forcedErrorMessage
        if let responseData,
           let parsed = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] {
            if let rpcError = extractJSONRPCErrorMessage(from: parsed) {
                isError = true
                errorMessage = rpcError
            } else if let result = parsed["result"] as? [String: Any],
                      let toolIsError = result["isError"] as? Bool,
                      toolIsError {
                isError = true
                errorMessage = "Tool returned an error"
            }
        }

        return MCPTrafficEvent(
            serverID: serverID,
            sessionID: sessionID,
            clientName: clientName,
            method: metadata.method,
            toolName: metadata.toolName,
            argumentsSummary: metadata.argumentsSummary,
            requestJSON: metadata.requestJSON,
            responseJSON: responseJSON,
            statusCode: isError && statusCode == 200 ? 500 : statusCode,
            durationMs: durationMs,
            isError: isError,
            errorMessage: errorMessage
        )
    }

    private static func summarizeArguments(_ args: [String: Any]) -> String {
        let pairs = args.keys.sorted().prefix(3).map { key -> String in
            let value = args[key]
            let formatted: String
            if let str = value as? String {
                let truncated = str.count > 36 ? "\(str.prefix(36))..." : str
                formatted = "\"\(truncated)\""
            } else if let num = value as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    formatted = num.boolValue ? "true" : "false"
                } else {
                    formatted = num.stringValue
                }
            } else if let array = value as? [Any] {
                formatted = "[\(array.count) items]"
            } else if let dict = value as? [String: Any] {
                formatted = "{\(dict.count) keys}"
            } else {
                formatted = "null"
            }
            return "\(key): \(formatted)"
        }
        let suffix = args.count > 3 ? ", +\(args.count - 3)" : ""
        return "{\(pairs.joined(separator: ", "))\(suffix)}"
    }

    private static func extractJSONRPCErrorMessage(from response: [String: Any]) -> String? {
        guard let error = response["error"] as? [String: Any] else { return nil }
        if let message = error["message"] as? String, !message.isEmpty {
            return message
        }
        if let code = error["code"] as? Int {
            return "JSON-RPC error \(code)"
        }
        return "JSON-RPC error"
    }

    private static func isMethodNotFoundError(_ response: [String: Any]) -> Bool {
        guard let error = response["error"] as? [String: Any],
              let code = error["code"] as? Int else {
            return false
        }
        return code == -32601
    }

    private static func parseToolInfo(from object: [String: Any]) -> MCPToolInfo? {
        guard let name = object["name"] as? String, !name.isEmpty else { return nil }
        let description = (object["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let inputSchema = object["inputSchema"] as? [String: Any] ?? [:]
        let rawSchemaJSON = prettyJSONString(from: inputSchema)

        let requiredSet = Set(inputSchema["required"] as? [String] ?? [])
        let rawProperties = inputSchema["properties"] as? [String: [String: Any]] ?? [:]

        let properties = rawProperties.keys.sorted { lhs, rhs in
            let lhsReq = requiredSet.contains(lhs)
            let rhsReq = requiredSet.contains(rhs)
            if lhsReq != rhsReq { return lhsReq }
            return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
        }.map { propName -> MCPToolSchemaProperty in
            let spec = rawProperties[propName] ?? [:]
            let rawType: String
            if let typeString = spec["type"] as? String {
                rawType = typeString
            } else if let typeList = spec["type"] as? [String] {
                rawType = typeList.filter { $0 != "null" }.first ?? typeList.first ?? "any"
            } else {
                rawType = "any"
            }
            let kind = MCPToolSchemaProperty.ValueKind(rawValue: rawType.lowercased()) ?? .unknown
            let enumValues = (spec["enum"] as? [Any])?.compactMap { item -> String? in
                if let str = item as? String { return str }
                if let num = item as? NSNumber { return num.stringValue }
                return nil
            }
            let defaultVal: String?
            if let defStr = spec["default"] as? String {
                defaultVal = defStr
            } else if let defNum = spec["default"] as? NSNumber {
                defaultVal = CFGetTypeID(defNum) == CFBooleanGetTypeID()
                    ? (defNum.boolValue ? "true" : "false")
                    : defNum.stringValue
            } else {
                defaultVal = nil
            }

            return MCPToolSchemaProperty(
                name: propName,
                type: kind,
                rawType: rawType,
                description: (spec["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                isRequired: requiredSet.contains(propName),
                enumValues: enumValues?.isEmpty == false ? enumValues : nil,
                defaultValue: defaultVal
            )
        }

        return MCPToolInfo(
            name: name,
            description: description?.isEmpty == false ? description : nil,
            properties: properties,
            rawSchemaJSON: rawSchemaJSON
        )
    }

    private static func parseResourceInfo(from object: [String: Any]) -> MCPResourceInfo? {
        guard let uri = object["uri"] as? String, !uri.isEmpty else { return nil }
        let name = (object["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = (object["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mimeType = object["mimeType"] as? String
        return MCPResourceInfo(
            uri: uri,
            name: (name?.isEmpty == false) ? name! : uri,
            description: description?.isEmpty == false ? description : nil,
            mimeType: mimeType
        )
    }

    private static func parsePromptInfo(from object: [String: Any]) -> MCPPromptInfo? {
        guard let name = object["name"] as? String, !name.isEmpty else { return nil }
        let description = (object["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArgs = object["arguments"] as? [[String: Any]] ?? []
        let args = rawArgs.compactMap { arg -> MCPPromptInfo.Argument? in
            guard let argName = arg["name"] as? String, !argName.isEmpty else { return nil }
            let argDesc = (arg["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isReq = (arg["required"] as? Bool) ?? false
            return MCPPromptInfo.Argument(
                name: argName,
                description: argDesc?.isEmpty == false ? argDesc : nil,
                isRequired: isReq
            )
        }
        return MCPPromptInfo(
            name: name,
            description: description?.isEmpty == false ? description : nil,
            arguments: args
        )
    }

    private static func parseToolCallResult(from responseData: Data, durationMs: Int) -> MCPToolCallResult {
        let rawJSON = prettyJSONString(from: responseData)
        guard let parsed = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return MCPToolCallResult(
                isError: true,
                textContent: rawJSON,
                rawJSON: rawJSON,
                durationMs: durationMs,
                executedAt: Date()
            )
        }

        if let rpcError = extractJSONRPCErrorMessage(from: parsed) {
            return MCPToolCallResult(
                isError: true,
                textContent: rpcError,
                rawJSON: rawJSON,
                durationMs: durationMs,
                executedAt: Date()
            )
        }

        if let result = parsed["result"] as? [String: Any] {
            let isError = (result["isError"] as? Bool) ?? false
            if let contentItems = result["content"] as? [[String: Any]], !contentItems.isEmpty {
                let parts = contentItems.compactMap { item -> String? in
                    let type = item["type"] as? String ?? "text"
                    if type == "text", let text = item["text"] as? String {
                        return text
                    }
                    if type == "image", let mime = item["mimeType"] as? String {
                        return "[Image content (\(mime))]"
                    }
                    if type == "resource", let resource = item["resource"] as? [String: Any] {
                        if let text = resource["text"] as? String { return text }
                        if let uri = resource["uri"] as? String { return "[Resource: \(uri)]" }
                    }
                    return prettyJSONString(from: item)
                }
                if !parts.isEmpty {
                    return MCPToolCallResult(
                        isError: isError,
                        textContent: parts.joined(separator: "\n\n"),
                        rawJSON: rawJSON,
                        durationMs: durationMs,
                        executedAt: Date()
                    )
                }
            }
            return MCPToolCallResult(
                isError: isError,
                textContent: prettyJSONString(from: result),
                rawJSON: rawJSON,
                durationMs: durationMs,
                executedAt: Date()
            )
        }

        return MCPToolCallResult(
            isError: false,
            textContent: rawJSON,
            rawJSON: rawJSON,
            durationMs: durationMs,
            executedAt: Date()
        )
    }

    // MARK: - Private Process Helpers

    private func nextGeneration(for serverID: UUID) -> UInt64 {
        let next = (generations[serverID] ?? 0) + 1
        generations[serverID] = next
        return next
    }

    private func terminate(_ managed: ManagedProcess) {
        let rootPID = managed.process.processIdentifier
        Self.kill(tree: rootPID, signal: SIGTERM)

        managed.killFallbackTask?.cancel()
        managed.killFallbackTask = Task {
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled, managed.process.isRunning else { return }
            Self.kill(tree: rootPID, signal: SIGKILL)
        }
    }

    private func handleTermination(
        serverID: UUID,
        generation: UInt64,
        terminationStatus: Int32,
        reason: Process.TerminationReason
    ) {
        guard let managed = processes[serverID], managed.generation == generation else {
            return
        }

        managed.killFallbackTask?.cancel()
        detachPipes(managed)
        flushRemainder(managed: managed, stream: .stdout)
        flushRemainder(managed: managed, stream: .stderr)
        failAllActiveWork(for: managed, error: .processExited)
        processes.removeValue(forKey: serverID)

        if managed.stoppingIntentionally {
            onLog?(serverID, LogEntry(stream: .system, message: "Stopped."))
            onStatusChange?(serverID, .stopped)
        } else if terminationStatus == 0 {
            onLog?(serverID, LogEntry(stream: .system, message: "Process exited cleanly (code 0)."))
            onStatusChange?(serverID, .stopped)
        } else {
            let reasonText = reason == .uncaughtSignal ? "signal \(terminationStatus)" : "exit code \(terminationStatus)"
            let message = "Process exited unexpectedly (\(reasonText))."
            onLog?(serverID, LogEntry(stream: .system, message: message))
            onStatusChange?(serverID, .failed("Exited (\(reasonText))"))
            onUnexpectedCrash?(serverID, reasonText)
        }
    }

    private func detachPipes(_ managed: ManagedProcess) {
        managed.stdoutPipe.fileHandleForReading.readabilityHandler = nil
        managed.stderrPipe.fileHandleForReading.readabilityHandler = nil
        try? managed.stdinPipe.fileHandleForWriting.close()
    }

    private func attachLineReader(
        handle: FileHandle,
        serverID: UUID,
        generation: UInt64,
        stream: LogEntry.Stream
    ) {
        handle.readabilityHandler = { [weak self] fileHandle in
            let chunk = fileHandle.availableData
            if chunk.isEmpty {
                fileHandle.readabilityHandler = nil
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.consumePipeChunk(chunk, serverID: serverID, generation: generation, stream: stream)
                }
            }
        }
    }

    private func consumePipeChunk(
        _ chunk: Data,
        serverID: UUID,
        generation: UInt64,
        stream: LogEntry.Stream
    ) {
        guard let managed = processes[serverID], managed.generation == generation else {
            return
        }

        if chunk.isEmpty {
            flushRemainder(managed: managed, stream: stream)
            return
        }

        switch stream {
        case .stdout:
            managed.stdoutBuffer.append(chunk)
            emitCompletedLines(from: &managed.stdoutBuffer, managed: managed, stream: .stdout)
        case .stderr:
            managed.stderrBuffer.append(chunk)
            emitCompletedLines(from: &managed.stderrBuffer, managed: managed, stream: .stderr)
        case .system:
            break
        }
    }

    private func emitCompletedLines(from buffer: inout Data, managed: ManagedProcess, stream: LogEntry.Stream) {
        while let newlineRange = buffer.range(of: Data([0x0A])) {
            let lineData = buffer.subdata(in: 0..<newlineRange.lowerBound)
            buffer.removeSubrange(0..<newlineRange.upperBound)
            var line = String(decoding: lineData, as: UTF8.self)
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            guard !line.isEmpty else { continue }
            if stream == .stdout {
                handleStdoutLine(line, managed: managed)
            } else {
                onLog?(managed.serverID, LogEntry(stream: stream, message: line))
            }
        }
    }

    private func flushRemainder(managed: ManagedProcess, stream: LogEntry.Stream) {
        let remainder: Data
        switch stream {
        case .stdout:
            remainder = managed.stdoutBuffer
            managed.stdoutBuffer.removeAll()
        case .stderr:
            remainder = managed.stderrBuffer
            managed.stderrBuffer.removeAll()
        case .system:
            return
        }
        guard !remainder.isEmpty else { return }
        let trailing = String(decoding: remainder, as: UTF8.self)
            .trimmingCharacters(in: .newlines)
        guard !trailing.isEmpty else { return }
        if stream == .stdout {
            handleStdoutLine(trailing, managed: managed)
        } else {
            onLog?(managed.serverID, LogEntry(stream: stream, message: trailing))
        }
    }

    private static func kill(tree rootPID: pid_t, signal: Int32) {
        guard rootPID > 0 else { return }
        let descendants = collectDescendantPIDs(of: rootPID)
        for pid in descendants.reversed() {
            Darwin.kill(pid, signal)
        }
        Darwin.kill(rootPID, signal)
    }

    private static func collectDescendantPIDs(of parentPID: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var queue: [pid_t] = [parentPID]
        var visited: Set<pid_t> = [parentPID]

        while !queue.isEmpty {
            let current = queue.removeFirst()
            for child in directChildPIDs(of: current) where !visited.contains(child) {
                visited.insert(child)
                result.append(child)
                queue.append(child)
            }
        }
        return result
    }

    private static func directChildPIDs(of parentPID: pid_t) -> [pid_t] {
        let initialCount = proc_listchildpids(parentPID, nil, 0)
        guard initialCount > 0 else { return [] }
        let bufferSize = Int(initialCount) + 16
        var pids = [pid_t](repeating: 0, count: bufferSize)
        let bytesWritten = proc_listchildpids(parentPID, &pids, Int32(bufferSize * MemoryLayout<pid_t>.size))
        guard bytesWritten > 0 else { return [] }
        let count = Int(bytesWritten) / MemoryLayout<pid_t>.size
        return pids.prefix(count).filter { $0 > 0 }
    }
}
