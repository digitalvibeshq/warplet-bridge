import Darwin
import Foundation

/// Supervises child `supergateway` processes that expose configured stdio MCP servers over Streamable HTTP.
final class MCPProcessManager: @unchecked Sendable {
    typealias LogHandler = @Sendable (_ serverID: String, _ entry: LogEntry) -> Void
    typealias StatusHandler = @Sendable (_ serverID: String, _ status: ServerStatus) -> Void

    private final class ManagedProcess: @unchecked Sendable {
        let serverID: String
        let process: Process
        let internalPort: Int
        let stdoutPipe: Pipe
        let stderrPipe: Pipe
        var stoppingIntentionally = false
        var readinessTask: Task<Void, Never>?

        init(serverID: String, process: Process, internalPort: Int, stdoutPipe: Pipe, stderrPipe: Pipe) {
            self.serverID = serverID
            self.process = process
            self.internalPort = internalPort
            self.stdoutPipe = stdoutPipe
            self.stderrPipe = stderrPipe
        }
    }

    private let lock = NSLock()
    private var processes: [String: ManagedProcess] = [:]
    private let onLog: LogHandler
    private let onStatusChange: StatusHandler

    init(onLog: @escaping LogHandler, onStatusChange: @escaping StatusHandler) {
        self.onLog = onLog
        self.onStatusChange = onStatusChange
    }

    func start(server: MCPServerConfig, bridgePort: Int) async {
        stop(serverID: server.id)

        let trimmedCommand = server.command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else {
            onLog(server.id, LogEntry(stream: .system, message: "Cannot start: command is empty."))
            onStatusChange(server.id, .failed("Command is empty"))
            return
        }

        onStatusChange(server.id, .starting)

        let internalPort: Int
        do {
            internalPort = try PortAllocator.allocateLocalPort()
        } catch {
            onLog(server.id, LogEntry(stream: .system, message: "Failed to allocate localhost port: \(error.localizedDescription)"))
            onStatusChange(server.id, .failed(error.localizedDescription))
            return
        }

        var environment = await ShellEnvironment.shared.environment()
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
            "--host", "127.0.0.1",
            "--port", String(internalPort),
            "--streamableHttpPath", "/mcp",
        ]
        process.environment = environment

        if let cwd = server.workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines), !cwd.isEmpty {
            let expanded = (cwd as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                process.currentDirectoryURL = URL(fileURLWithPath: expanded)
            } else {
                onLog(server.id, LogEntry(stream: .system, message: "Working directory not found (\(expanded)); using default."))
            }
        }

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        let managed = ManagedProcess(
            serverID: server.id,
            process: process,
            internalPort: internalPort,
            stdoutPipe: stdoutPipe,
            stderrPipe: stderrPipe
        )

        onLog(
            server.id,
            LogEntry(
                stream: .system,
                message: "Starting via supergateway on internal port \(internalPort): \(trimmedCommand)"
            )
        )

        attachLineReader(handle: stdoutPipe.fileHandleForReading, serverID: server.id, stream: .stdout)
        attachLineReader(handle: stderrPipe.fileHandleForReading, serverID: server.id, stream: .stderr)

        process.terminationHandler = { [weak self] terminated in
            self?.handleTermination(managed: managed, terminationStatus: terminated.terminationStatus, reason: terminated.terminationReason)
        }

        lock.withLock {
            processes[server.id] = managed
        }

        do {
            try process.run()
        } catch {
            detachReaders(managed)
            lock.withLock {
                if processes[server.id] === managed {
                    processes.removeValue(forKey: server.id)
                }
            }
            let message = "Failed to launch process: \(error.localizedDescription)"
            onLog(server.id, LogEntry(stream: .system, message: message))
            onStatusChange(server.id, .failed(message))
            return
        }

        let pid = process.processIdentifier
        onLog(server.id, LogEntry(stream: .system, message: "Launched supergateway (PID \(pid)), waiting for HTTP listener..."))

        managed.readinessTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            let deadline = Date().addingTimeInterval(45)

            while !Task.isCancelled && Date() < deadline {
                if !process.isRunning {
                    return
                }
                if PortAllocator.isPortAcceptingConnections(internalPort) {
                    let stillCurrent = self.lock.withLock { self.processes[server.id] === managed && !managed.stoppingIntentionally }
                    if stillCurrent {
                        self.onLog(
                            server.id,
                            LogEntry(
                                stream: .system,
                                message: "Ready at \(server.endpointURL(port: bridgePort))"
                            )
                        )
                        self.onStatusChange(server.id, .running(pid: pid, port: internalPort))
                    }
                    return
                }
                try? await Task.sleep(for: .milliseconds(150))
            }

            guard !Task.isCancelled else { return }
            let stillCurrent = self.lock.withLock { self.processes[server.id] === managed && !managed.stoppingIntentionally }
            if stillCurrent && process.isRunning {
                self.onLog(server.id, LogEntry(stream: .system, message: "Timed out waiting for supergateway on port \(internalPort)."))
                self.onStatusChange(server.id, .failed("Timed out waiting for listener"))
                self.stop(serverID: server.id)
            }
        }
    }

    func stop(serverID: String) {
        let managed: ManagedProcess? = lock.withLock {
            guard let existing = processes[serverID] else { return nil }
            existing.stoppingIntentionally = true
            existing.readinessTask?.cancel()
            return existing
        }

        guard let managed else { return }

        onStatusChange(serverID, .stopping)
        onLog(serverID, LogEntry(stream: .system, message: "Stopping process (PID \(managed.process.processIdentifier))..."))

        let rootPID = managed.process.processIdentifier
        terminateProcessTree(rootPID: rootPID, force: false)

        if managed.process.isRunning {
            managed.process.terminate()
        }

        // Escalate to SIGKILL if anything in the tree refuses to exit cleanly.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1.5) {
            if managed.process.isRunning {
                Self.terminateProcessTreeStatic(rootPID: rootPID, force: true)
                kill(rootPID, SIGKILL)
            }
        }
    }

    /// Synchronously stops all running child process trees (used on app termination).
    func stopAllSynchronously() {
        let active: [ManagedProcess] = lock.withLock {
            let values = Array(processes.values)
            for item in values {
                item.stoppingIntentionally = true
                item.readinessTask?.cancel()
            }
            processes.removeAll()
            return values
        }

        for item in active {
            let pid = item.process.processIdentifier
            detachReaders(item)
            terminateProcessTree(rootPID: pid, force: false)
            if item.process.isRunning {
                item.process.terminate()
            }
        }

        let deadline = Date().addingTimeInterval(1.0)
        while Date() < deadline && active.contains(where: { $0.process.isRunning }) {
            usleep(50_000)
        }

        for item in active where item.process.isRunning {
            let pid = item.process.processIdentifier
            terminateProcessTree(rootPID: pid, force: true)
            kill(pid, SIGKILL)
        }
    }

    // MARK: - Private Helpers

    private func handleTermination(
        managed: ManagedProcess,
        terminationStatus: Int32,
        reason: Process.TerminationReason
    ) {
        managed.readinessTask?.cancel()
        detachReaders(managed)

        let wasIntentional: Bool = lock.withLock {
            let intentional = managed.stoppingIntentionally
            if processes[managed.serverID] === managed {
                processes.removeValue(forKey: managed.serverID)
            }
            return intentional
        }

        if wasIntentional {
            onLog(managed.serverID, LogEntry(stream: .system, message: "Stopped."))
            onStatusChange(managed.serverID, .stopped)
        } else if terminationStatus == 0 {
            onLog(managed.serverID, LogEntry(stream: .system, message: "Process exited cleanly (code 0)."))
            onStatusChange(managed.serverID, .stopped)
        } else {
            let reasonText = reason == .uncaughtSignal ? "signal \(terminationStatus)" : "exit code \(terminationStatus)"
            let message = "Process exited unexpectedly (\(reasonText))."
            onLog(managed.serverID, LogEntry(stream: .system, message: message))
            onStatusChange(managed.serverID, .failed("Exited (\(reasonText))"))
        }
    }

    private func detachReaders(_ managed: ManagedProcess) {
        managed.stdoutPipe.fileHandleForReading.readabilityHandler = nil
        managed.stderrPipe.fileHandleForReading.readabilityHandler = nil
    }

    private func attachLineReader(handle: FileHandle, serverID: String, stream: LogEntry.Stream) {
        final class LineBuffer: @unchecked Sendable {
            let lock = NSLock()
            var remainder = Data()
        }

        let buffer = LineBuffer()
        let onLog = self.onLog

        handle.readabilityHandler = { fileHandle in
            let chunk = fileHandle.availableData
            if chunk.isEmpty {
                fileHandle.readabilityHandler = nil
                let trailing: String? = buffer.lock.withLock {
                    guard !buffer.remainder.isEmpty else { return nil }
                    let text = String(decoding: buffer.remainder, as: UTF8.self)
                    buffer.remainder.removeAll()
                    return text
                }
                if let trailing, !trailing.isEmpty {
                    onLog(serverID, LogEntry(stream: stream, message: trailing))
                }
                return
            }

            let lines: [String] = buffer.lock.withLock {
                buffer.remainder.append(chunk)
                var extracted: [String] = []
                while let newlineRange = buffer.remainder.range(of: Data([0x0A])) {
                    let lineData = buffer.remainder.subdata(in: 0..<newlineRange.lowerBound)
                    buffer.remainder.removeSubrange(0..<newlineRange.upperBound)
                    var line = String(decoding: lineData, as: UTF8.self)
                    if line.hasSuffix("\r") {
                        line.removeLast()
                    }
                    if !line.isEmpty {
                        extracted.append(line)
                    }
                }
                return extracted
            }

            for line in lines {
                onLog(serverID, LogEntry(stream: stream, message: line))
            }
        }
    }

    private func terminateProcessTree(rootPID: pid_t, force: Bool) {
        Self.terminateProcessTreeStatic(rootPID: rootPID, force: force)
    }

    private static func terminateProcessTreeStatic(rootPID: pid_t, force: Bool) {
        guard rootPID > 0 else { return }
        let signal: Int32 = force ? SIGKILL : SIGTERM
        let descendants = collectDescendantPIDs(of: rootPID)
        // Signal leaves first, then parent.
        for pid in descendants.reversed() {
            kill(pid, signal)
        }
        kill(rootPID, signal)
    }

    private static func collectDescendantPIDs(of parentPID: pid_t) -> [pid_t] {
        var result: [pid_t] = []
        var queue: [pid_t] = [parentPID]
        var visited: Set<pid_t> = [parentPID]

        while !queue.isEmpty {
            let current = queue.removeFirst()
            let children = directChildPIDs(of: current)
            for child in children where !visited.contains(child) {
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
