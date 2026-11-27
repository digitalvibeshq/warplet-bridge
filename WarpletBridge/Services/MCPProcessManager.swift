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
        var sessions: Set<String> = []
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

    private let shell: ShellEnvironment
    private var processes: [UUID: ManagedProcess] = [:]
    private var generations: [UUID: UInt64] = [:]

    var onLog: ((UUID, LogEntry) -> Void)?
    var onStatusChange: ((UUID, ServerStatus) -> Void)?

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
        onLog?(
            server.id,
            LogEntry(stream: .system, message: "Running (PID \(pid)) at \(server.endpointURL(port: bridgePort))")
        )
        onStatusChange?(server.id, .running(pid: pid))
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

        let containsInitialize = messages.contains { ($0["method"] as? String) == "initialize" }
        let effectiveSessionID: String
        let createdSession: Bool

        if let sessionID, !sessionID.isEmpty {
            guard managed.sessions.contains(sessionID) else {
                throw MCPBridgeError.unknownSession
            }
            effectiveSessionID = sessionID
            createdSession = false
        } else if containsInitialize {
            let newID = UUID().uuidString.lowercased()
            managed.sessions.insert(newID)
            effectiveSessionID = newID
            createdSession = true
        } else {
            throw MCPBridgeError.missingSessionID
        }

        var requestEntries: [(index: Int, message: [String: Any])] = []
        for (index, message) in messages.enumerated() {
            if isJSONRPCRequest(message) {
                requestEntries.append((index: index, message: message))
            } else {
                try writeJSONLine(message, to: managed)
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
                managed.sessions.remove(effectiveSessionID)
            }
            throw error
        }

        do {
            let orderedPayloads = try await executePreparedRequests(
                preparedEntries,
                serverID: serverID,
                generation: generation,
                sessionID: effectiveSessionID
            )
            return .responses(sessionID: effectiveSessionID, payloads: orderedPayloads, isBatch: isBatch)
        } catch {
            if createdSession {
                managed.sessions.remove(effectiveSessionID)
            }
            throw error
        }
    }

    private func executePreparedRequests(
        _ preparedEntries: [(index: Int, prepared: PreparedRequest)],
        serverID: UUID,
        generation: UInt64,
        sessionID: String
    ) async throws -> [Data] {
        if preparedEntries.count == 1, let single = preparedEntries.first {
            let payload = try await awaitPreparedRequest(
                single.prepared,
                serverID: serverID,
                generation: generation,
                sessionID: sessionID
            )
            return [payload]
        }

        var responsesByIndex: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            for entry in preparedEntries {
                let prepared = entry.prepared
                let index = entry.index
                group.addTask {
                    let response = try await self.awaitPreparedRequest(
                        prepared,
                        serverID: serverID,
                        generation: generation,
                        sessionID: sessionID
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

    func openEventStream(serverID: UUID, sessionID: String?) throws -> (sessionID: String, stream: AsyncStream<Data>) {
        guard let managed = processes[serverID], managed.process.isRunning else {
            throw MCPBridgeError.serverNotRunning
        }
        guard let sessionID, !sessionID.isEmpty else {
            throw MCPBridgeError.missingSessionID
        }
        guard managed.sessions.contains(sessionID) else {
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
        guard managed.sessions.remove(sessionID) != nil else {
            throw MCPBridgeError.unknownSession
        }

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

    // MARK: - JSON-RPC Helpers

    private struct PreparedRequest: Sendable {
        let internalID: Int64
        let originalID: JSONRPCID
        let lineData: Data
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
        return PreparedRequest(internalID: internalID, originalID: originalID, lineData: lineData)
    }

    private func awaitPreparedRequest(
        _ prepared: PreparedRequest,
        serverID: UUID,
        generation: UInt64,
        sessionID: String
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
                    try? await Task.sleep(for: Self.requestTimeout)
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

        managed.sessions.removeAll()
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
