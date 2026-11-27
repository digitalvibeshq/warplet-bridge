import Darwin
import Foundation

/// Supervises child `supergateway` processes that expose configured stdio MCP servers over Streamable HTTP.
@MainActor
final class MCPProcessManager {
    private final class ManagedProcess {
        let serverID: UUID
        let generation: UInt64
        let process: Process
        let internalPort: Int
        let stdoutPipe: Pipe
        let stderrPipe: Pipe
        var stdoutBuffer = Data()
        var stderrBuffer = Data()
        var stoppingIntentionally = false
        var readinessTask: Task<Void, Never>?
        var killFallbackTask: Task<Void, Never>?

        init(
            serverID: UUID,
            generation: UInt64,
            process: Process,
            internalPort: Int,
            stdoutPipe: Pipe,
            stderrPipe: Pipe
        ) {
            self.serverID = serverID
            self.generation = generation
            self.process = process
            self.internalPort = internalPort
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

    func start(server: MCPServerConfig, bridgePort: Int) async {
        let generation = nextGeneration(for: server.id)

        if let existing = processes.removeValue(forKey: server.id) {
            existing.stoppingIntentionally = true
            existing.readinessTask?.cancel()
            detachReaders(existing)
            terminate(existing)
        }

        let trimmedCommand = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else {
            onLog?(server.id, LogEntry(stream: .system, message: "Cannot start: command is empty."))
            onStatusChange?(server.id, .failed("Command is empty"))
            return
        }

        onStatusChange?(server.id, .starting)

        let internalPort: Int
        do {
            internalPort = try PortAllocator.allocateLocalPort()
        } catch {
            onLog?(server.id, LogEntry(stream: .system, message: "Failed to allocate localhost port: \(error.localizedDescription)"))
            onStatusChange?(server.id, .failed(error.localizedDescription))
            return
        }

        var environment = await shell.environment()
        guard generations[server.id] == generation else { return }

        for (key, value) in server.environment where !key.isEmpty {
            environment[key] = value
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = [
            "npx",
            "-y",
            "supergateway",
            "--stdio", trimmedCommand,
            "--outputTransport", "streamableHttp",
            "--stateful",
            "--host", BridgeURL.host,
            "--port", String(internalPort),
            "--streamableHttpPath", "/mcp",
        ]
        process.environment = environment

        if let cwd = server.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let expanded = (cwd as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                process.currentDirectoryURL = URL(fileURLWithPath: expanded)
            } else {
                onLog?(server.id, LogEntry(stream: .system, message: "Working directory not found (\(expanded)); using default."))
            }
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let managed = ManagedProcess(
            serverID: server.id,
            generation: generation,
            process: process,
            internalPort: internalPort,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe
        )

        onLog?(
            server.id,
            LogEntry(
                stream: .system,
                message: "Starting via supergateway on internal port \(internalPort): \(trimmedCommand)"
            )
        )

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
            detachReaders(managed)
            if processes[server.id] === managed {
                processes.removeValue(forKey: server.id)
            }
            let message = "Failed to launch process: \(error.localizedDescription)"
            onLog?(server.id, LogEntry(stream: .system, message: message))
            onStatusChange?(server.id, .failed(message))
            return
        }

        let pid = process.processIdentifier
        onLog?(server.id, LogEntry(stream: .system, message: "Launched supergateway (PID \(pid)), waiting for HTTP listener..."))

        managed.readinessTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(45)

            while !Task.isCancelled && Date() < deadline {
                guard let self, self.processes[serverID] === managed, !managed.stoppingIntentionally else {
                    return
                }
                if !managed.process.isRunning {
                    return
                }
                let ready = await Task.detached(priority: .utility) {
                    PortAllocator.isPortAcceptingConnections(internalPort)
                }.value
                if ready {
                    guard self.processes[serverID] === managed, !managed.stoppingIntentionally else {
                        return
                    }
                    self.onLog?(
                        serverID,
                        LogEntry(stream: .system, message: "Ready at \(server.endpointURL(port: bridgePort))")
                    )
                    self.onStatusChange?(serverID, .running(pid: pid, port: internalPort))
                    return
                }
                try? await Task.sleep(for: .milliseconds(150))
            }

            guard !Task.isCancelled,
                  let self,
                  self.processes[serverID] === managed,
                  !managed.stoppingIntentionally,
                  managed.process.isRunning else {
                return
            }

            self.onLog?(serverID, LogEntry(stream: .system, message: "Timed out waiting for supergateway on port \(internalPort)."))
            self.onStatusChange?(serverID, .failed("Timed out waiting for listener"))
            self.stop(serverID: serverID)
        }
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
        managed.readinessTask?.cancel()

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
            item.readinessTask?.cancel()
            item.killFallbackTask?.cancel()
            detachReaders(item)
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

    // MARK: - Private Helpers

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

        managed.readinessTask?.cancel()
        managed.killFallbackTask?.cancel()
        detachReaders(managed)
        flushRemainder(managed: managed, stream: .stdout)
        flushRemainder(managed: managed, stream: .stderr)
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

    private func detachReaders(_ managed: ManagedProcess) {
        managed.stdoutPipe.fileHandleForReading.readabilityHandler = nil
        managed.stderrPipe.fileHandleForReading.readabilityHandler = nil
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
            emitCompletedLines(from: &managed.stdoutBuffer, serverID: serverID, stream: .stdout)
        case .stderr:
            managed.stderrBuffer.append(chunk)
            emitCompletedLines(from: &managed.stderrBuffer, serverID: serverID, stream: .stderr)
        case .system:
            break
        }
    }

    private func emitCompletedLines(from buffer: inout Data, serverID: UUID, stream: LogEntry.Stream) {
        while let newlineRange = buffer.range(of: Data([0x0A])) {
            let lineData = buffer.subdata(in: 0..<newlineRange.lowerBound)
            buffer.removeSubrange(0..<newlineRange.upperBound)
            var line = String(decoding: lineData, as: UTF8.self)
            if line.hasSuffix("\r") {
                line.removeLast()
            }
            if !line.isEmpty {
                onLog?(serverID, LogEntry(stream: stream, message: line))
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
        if !trailing.isEmpty {
            onLog?(managed.serverID, LogEntry(stream: stream, message: trailing))
        }
    }

    private static func kill(tree rootPID: pid_t, signal: Int32) {
        guard rootPID > 0 else { return }
        let descendants = collectDescendantPIDs(of: rootPID)
        // Signal leaves first, then parent.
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
