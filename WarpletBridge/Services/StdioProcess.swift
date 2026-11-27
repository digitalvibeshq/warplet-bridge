import Darwin
import Foundation

/// Supervises a single child stdio process in its own Darwin process group (`POSIX_SPAWN_SETPGROUP`).
/// Guarantees that stopping tears down the entire process group (`kill(-pgid, SIGTERM)` -> `SIGKILL`),
/// even if a wrapper like `npx` exits and reparents `node`, and bounds line buffers against OOM.
final class StdioProcess: @unchecked Sendable {
    struct ExitStatus: Sendable, Equatable {
        let exitCode: Int32
        let terminationSignal: Int32
        var isNormalZeroExit: Bool { exitCode == 0 && terminationSignal == 0 }

        var summaryText: String {
            if terminationSignal != 0 {
                return "Terminated by signal \(terminationSignal)"
            }
            return "Exited with status \(exitCode)"
        }
    }

    enum SpawnError: LocalizedError {
        case pipeCreationFailed(Int32)
        case spawnFailed(Int32)
        case stdinClosed

        var errorDescription: String? {
            switch self {
            case .pipeCreationFailed(let code):
                return "Failed to create stdio pipes: \(String(cString: strerror(code)))"
            case .spawnFailed(let code):
                return "Failed to launch process: \(String(cString: strerror(code)))"
            case .stdinClosed:
                return "Process stdin is closed."
            }
        }
    }

    static let maxStdoutLineBytes = 16 * 1024 * 1024 // 16 MB safety cap per JSON-RPC line
    static let maxStderrLineBytes = 256 * 1024       // 256 KB safety cap per log line

    let pid: pid_t
    let processGroupID: pid_t

    private let ioQueue: DispatchQueue
    private let stateLock = NSLock()
    private var stdinFD: Int32
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var processSource: DispatchSourceProcess?
    private var hasExited = false
    private var isStopping = false
    private var stdoutBuffer = Data()
    private var stderrBuffer = Data()
    private var droppingOversizedStdoutLine = false
    private var droppingOversizedStderrLine = false

    private let onStdoutLine: @Sendable (Data) -> Void
    private let onStderrLine: @Sendable (String) -> Void
    private let onExit: @Sendable (ExitStatus) -> Void

    init(
        executablePath: String,
        arguments: [String],
        environment: [String: String],
        workingDirectory: String?,
        onStdoutLine: @escaping @Sendable (Data) -> Void,
        onStderrLine: @escaping @Sendable (String) -> Void,
        onExit: @escaping @Sendable (ExitStatus) -> Void
    ) throws {
        self.onStdoutLine = onStdoutLine
        self.onStderrLine = onStderrLine
        self.onExit = onExit
        self.ioQueue = DispatchQueue(label: "dev.digitalvibes.warplet.bridge.stdio.\(UUID().uuidString)")

        var inPipe: [Int32] = [-1, -1]
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]

        func closeAllPipes() {
            for fd in inPipe + outPipe + errPipe where fd >= 0 {
                Darwin.close(fd)
            }
        }

        guard Darwin.pipe(&inPipe) == 0,
              Darwin.pipe(&outPipe) == 0,
              Darwin.pipe(&errPipe) == 0 else {
            let err = errno
            closeAllPipes()
            throw SpawnError.pipeCreationFailed(err)
        }

        // Prevent child process from inheriting the parent-side pipe ends.
        _ = fcntl(inPipe[1], F_SETFD, FD_CLOEXEC)
        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(errPipe[0], F_SETFD, FD_CLOEXEC)

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, inPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, inPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, outPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[1])

        if let workingDirectory, !workingDirectory.isEmpty {
            let expanded = (workingDirectory as NSString).expandingTildeInPath
            _ = expanded.withCString { cPath in
                posix_spawn_file_actions_addchdir_np(&fileActions, cPath)
            }
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }

        // Place child in its own process group (pgroup = 0 -> pgid == child pid).
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        let argvStrings = [executablePath] + arguments
        let envStrings = environment.map { "\($0.key)=\($0.value)" }

        let cArgv = argvStrings.map { strdup($0) } + [nil]
        let cEnvp = envStrings.map { strdup($0) } + [nil]
        defer {
            for ptr in cArgv { free(ptr) }
            for ptr in cEnvp { free(ptr) }
        }

        var spawnedPID: pid_t = 0
        let spawnResult = executablePath.withCString { execCString in
            posix_spawn(&spawnedPID, execCString, &fileActions, &attr, cArgv, cEnvp)
        }

        // Close child-side pipe ends in parent immediately.
        Darwin.close(inPipe[0])
        Darwin.close(outPipe[1])
        Darwin.close(errPipe[1])

        guard spawnResult == 0, spawnedPID > 0 else {
            Darwin.close(inPipe[1])
            Darwin.close(outPipe[0])
            Darwin.close(errPipe[0])
            throw SpawnError.spawnFailed(spawnResult)
        }

        // Make parent read ends non-blocking for DispatchSourceRead.
        _ = fcntl(outPipe[0], F_SETFL, fcntl(outPipe[0], F_GETFL) | O_NONBLOCK)
        _ = fcntl(errPipe[0], F_SETFL, fcntl(errPipe[0], F_GETFL) | O_NONBLOCK)
        // Ignore SIGPIPE on stdin writes to an already-exiting child.
        _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)

        self.pid = spawnedPID
        self.processGroupID = spawnedPID
        self.stdinFD = inPipe[1]

        startReadersAndExitMonitor(stdoutFD: outPipe[0], stderrFD: errPipe[0])
    }

    deinit {
        closeStdinIfNeeded()
    }

    /// Writes `data` (expected to be newline-delimited JSON) to child stdin.
    func write(_ data: Data) throws {
        stateLock.lock()
        let fd = stdinFD
        let exiting = hasExited || isStopping
        stateLock.unlock()

        guard fd >= 0, !exiting else {
            throw SpawnError.stdinClosed
        }

        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuffer.count {
                let written = Darwin.write(fd, base.advanced(by: totalWritten), rawBuffer.count - totalWritten)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw SpawnError.stdinClosed
                }
                totalWritten += written
            }
        }
    }

    /// Gracefully terminates the entire process group (`SIGTERM`), followed unconditionally by
    /// `SIGKILL` to the process group after `gracePeriodSeconds` if any descendant remains alive.
    func terminate(gracePeriodSeconds: TimeInterval = 1.5) {
        stateLock.lock()
        isStopping = true
        stateLock.unlock()

        closeStdinIfNeeded()

        let pgid = processGroupID
        if pgid > 0 {
            _ = Darwin.kill(-pgid, SIGTERM)
        }

        // Always check the entire process group after the grace period, even if the root PID exited
        // (prevents orphaned `node` children reparented after an `npx` wrapper exits).
        let delay = DispatchTime.now() + gracePeriodSeconds
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: delay) {
            if pgid > 0, Darwin.kill(-pgid, 0) == 0 {
                _ = Darwin.kill(-pgid, SIGKILL)
            }
        }
    }

    /// Synchronous process-group termination for app shutdown (`applicationWillTerminate`).
    func terminateImmediatelySync() {
        stateLock.lock()
        isStopping = true
        stateLock.unlock()

        closeStdinIfNeeded()

        let pgid = processGroupID
        guard pgid > 0 else { return }
        _ = Darwin.kill(-pgid, SIGTERM)
        usleep(100_000) // 100 ms brief grace window for clean flush
        if Darwin.kill(-pgid, 0) == 0 {
            _ = Darwin.kill(-pgid, SIGKILL)
        }
    }

    // MARK: - Dispatch Sources

    private func startReadersAndExitMonitor(stdoutFD: Int32, stderrFD: Int32) {
        let outSource = DispatchSource.makeReadSource(fileDescriptor: stdoutFD, queue: ioQueue)
        outSource.setEventHandler { [weak self] in
            self?.drainFD(stdoutFD, isStdout: true, source: outSource)
        }
        outSource.setCancelHandler {
            Darwin.close(stdoutFD)
        }
        self.stdoutSource = outSource
        outSource.resume()

        let errSource = DispatchSource.makeReadSource(fileDescriptor: stderrFD, queue: ioQueue)
        errSource.setEventHandler { [weak self] in
            self?.drainFD(stderrFD, isStdout: false, source: errSource)
        }
        errSource.setCancelHandler {
            Darwin.close(stderrFD)
        }
        self.stderrSource = errSource
        errSource.resume()

        let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        procSource.setEventHandler { [weak self] in
            self?.handleProcessExit()
        }
        self.processSource = procSource
        procSource.resume()

        // Guard against the child exiting before the process DispatchSource was resumed.
        ioQueue.async { [weak self] in
            self?.reapIfAlreadyExited()
        }
    }

    private func drainFD(_ fd: Int32, isStdout: Bool, source: DispatchSourceRead) {
        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                let data = Data(bytes: chunk, count: count)
                if isStdout {
                    appendStdoutChunk(data)
                } else {
                    appendStderrChunk(data)
                }
            } else if count == 0 {
                flushRemainder(isStdout: isStdout)
                source.cancel()
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                flushRemainder(isStdout: isStdout)
                source.cancel()
                return
            }
        }
    }

    private func appendStdoutChunk(_ chunk: Data) {
        let newline: UInt8 = 0x0A
        var startIndex = chunk.startIndex

        while startIndex < chunk.endIndex {
            if let nlIndex = chunk[startIndex...].firstIndex(of: newline) {
                let segment = chunk[startIndex..<nlIndex]
                if droppingOversizedStdoutLine {
                    droppingOversizedStdoutLine = false
                } else {
                    if stdoutBuffer.count + segment.count > Self.maxStdoutLineBytes {
                        stdoutBuffer.removeAll(keepingCapacity: false)
                        onStderrLine("Dropped oversized stdout line exceeding \(Self.maxStdoutLineBytes / (1024 * 1024)) MB limit.")
                    } else {
                        stdoutBuffer.append(contentsOf: segment)
                        let line = trimCarriageReturn(stdoutBuffer)
                        stdoutBuffer.removeAll(keepingCapacity: stdoutBuffer.count < 65_536)
                        if !line.isEmpty {
                            onStdoutLine(line)
                        }
                    }
                }
                startIndex = chunk.index(after: nlIndex)
            } else {
                let segment = chunk[startIndex..<chunk.endIndex]
                if !droppingOversizedStdoutLine {
                    if stdoutBuffer.count + segment.count > Self.maxStdoutLineBytes {
                        stdoutBuffer.removeAll(keepingCapacity: false)
                        droppingOversizedStdoutLine = true
                        onStderrLine("Dropped oversized stdout line exceeding \(Self.maxStdoutLineBytes / (1024 * 1024)) MB limit.")
                    } else {
                        stdoutBuffer.append(contentsOf: segment)
                    }
                }
                break
            }
        }
    }

    private func appendStderrChunk(_ chunk: Data) {
        let newline: UInt8 = 0x0A
        var startIndex = chunk.startIndex

        while startIndex < chunk.endIndex {
            if let nlIndex = chunk[startIndex...].firstIndex(of: newline) {
                let segment = chunk[startIndex..<nlIndex]
                if droppingOversizedStderrLine {
                    droppingOversizedStderrLine = false
                } else {
                    if stderrBuffer.count + segment.count > Self.maxStderrLineBytes {
                        let line = String(decoding: trimCarriageReturn(stderrBuffer), as: UTF8.self)
                        stderrBuffer.removeAll(keepingCapacity: false)
                        if !line.isEmpty {
                            onStderrLine(line + " ... (truncated)")
                        }
                    } else {
                        stderrBuffer.append(contentsOf: segment)
                        let line = String(decoding: trimCarriageReturn(stderrBuffer), as: UTF8.self)
                        stderrBuffer.removeAll(keepingCapacity: stderrBuffer.count < 8_192)
                        if !line.isEmpty {
                            onStderrLine(line)
                        }
                    }
                }
                startIndex = chunk.index(after: nlIndex)
            } else {
                let segment = chunk[startIndex..<chunk.endIndex]
                if !droppingOversizedStderrLine {
                    if stderrBuffer.count + segment.count > Self.maxStderrLineBytes {
                        let line = String(decoding: trimCarriageReturn(stderrBuffer), as: UTF8.self)
                        stderrBuffer.removeAll(keepingCapacity: false)
                        droppingOversizedStderrLine = true
                        if !line.isEmpty {
                            onStderrLine(line + " ... (truncated)")
                        }
                    } else {
                        stderrBuffer.append(contentsOf: segment)
                    }
                }
                break
            }
        }
    }

    private func flushRemainder(isStdout: Bool) {
        if isStdout {
            guard !droppingOversizedStdoutLine, !stdoutBuffer.isEmpty else {
                stdoutBuffer.removeAll(keepingCapacity: false)
                return
            }
            let line = trimCarriageReturn(stdoutBuffer)
            stdoutBuffer.removeAll(keepingCapacity: false)
            if !line.isEmpty {
                onStdoutLine(line)
            }
        } else {
            guard !droppingOversizedStderrLine, !stderrBuffer.isEmpty else {
                stderrBuffer.removeAll(keepingCapacity: false)
                return
            }
            let line = String(decoding: trimCarriageReturn(stderrBuffer), as: UTF8.self)
            stderrBuffer.removeAll(keepingCapacity: false)
            if !line.isEmpty {
                onStderrLine(line)
            }
        }
    }

    private func trimCarriageReturn(_ data: Data) -> Data {
        if data.last == 0x0D {
            return data.dropLast()
        }
        return data
    }

    private func reapIfAlreadyExited() {
        var rawStatus: Int32 = 0
        let waited = Darwin.waitpid(pid, &rawStatus, WNOHANG)
        if waited == pid {
            finishWithRawStatus(rawStatus)
        }
    }

    private func handleProcessExit() {
        var rawStatus: Int32 = 0
        let waited = Darwin.waitpid(pid, &rawStatus, WNOHANG)
        if waited == pid {
            finishWithRawStatus(rawStatus)
        } else if waited == 0 {
            // Rare: process event arrived just before kernel marked zombie; wait briefly.
            let blockingWait = Darwin.waitpid(pid, &rawStatus, 0)
            if blockingWait == pid {
                finishWithRawStatus(rawStatus)
            }
        }
    }

    private func finishWithRawStatus(_ rawStatus: Int32) {
        stateLock.lock()
        if hasExited {
            stateLock.unlock()
            return
        }
        hasExited = true
        stateLock.unlock()

        processSource?.cancel()
        processSource = nil
        closeStdinIfNeeded()

        let status = Self.decodeWaitStatus(rawStatus)
        onExit(status)
    }

    private func closeStdinIfNeeded() {
        stateLock.lock()
        let fd = stdinFD
        stdinFD = -1
        stateLock.unlock()

        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    private static func decodeWaitStatus(_ rawStatus: Int32) -> ExitStatus {
        let signal = rawStatus & 0x7f
        if signal == 0 {
            let code = (rawStatus >> 8) & 0xff
            return ExitStatus(exitCode: code, terminationSignal: 0)
        }
        return ExitStatus(exitCode: 0, terminationSignal: signal)
    }
}
