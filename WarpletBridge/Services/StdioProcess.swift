import Darwin
import Foundation

/// Supervises a single child stdio process in its own Darwin process group (`POSIX_SPAWN_SETPGROUP`).
/// Guarantees:
/// - Stopping tears down the entire process group (`kill(-pgid, SIGTERM)` -> `SIGKILL`), even if a
///   wrapper like `npx` exits and reparents `node`.
/// - Stdin writes are non-blocking and queued FIFO on `ioQueue` with an on-demand `DispatchSourceWrite`,
///   so a stalled child process that stops reading stdin can never freeze the main actor.
/// - The exit monitor strongly retains `self` until `waitpid` reaps the child, preventing zombies
///   even if callers drop their reference right after calling `terminate()`.
/// - Stdout and stderr pipes are synchronously drained on the serial `ioQueue` before `onExit` fires,
///   preserving strict FIFO ordering of final output before process exit.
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
        case stdinBufferFull

        var errorDescription: String? {
            switch self {
            case .pipeCreationFailed(let code):
                return "Failed to create stdio pipes: \(String(cString: strerror(code)))"
            case .spawnFailed(let code):
                return "Failed to launch process: \(String(cString: strerror(code)))"
            case .stdinClosed:
                return "Process stdin is closed."
            case .stdinBufferFull:
                return "Process stdin write buffer is full (child is not reading stdin)."
            }
        }
    }

    static let maxStdoutLineBytes = 16 * 1024 * 1024 // 16 MB safety cap per JSON-RPC line
    static let maxStderrLineBytes = 256 * 1024       // 256 KB safety cap per log line
    static let maxPendingStdinBytes = 16 * 1024 * 1024 // 16 MB outbound queue cap

    /// Bounded newline-delimited reader shared by both stdout and stderr pipes.
    private struct LineBuffer {
        let maxBytes: Int
        let retainCapacityThreshold: Int
        private var buffer = Data()
        private var droppingOversized = false

        mutating func append(
            _ chunk: Data,
            onLine: (Data) -> Void,
            onOversized: (Data) -> Void
        ) {
            let newline: UInt8 = 0x0A
            var startIndex = chunk.startIndex

            while startIndex < chunk.endIndex {
                if let nlIndex = chunk[startIndex...].firstIndex(of: newline) {
                    let segment = chunk[startIndex..<nlIndex]
                    if droppingOversized {
                        droppingOversized = false
                    } else if buffer.count + segment.count > maxBytes {
                        let partial = trimCarriageReturn(buffer)
                        buffer.removeAll(keepingCapacity: false)
                        onOversized(partial)
                    } else {
                        buffer.append(contentsOf: segment)
                        let line = trimCarriageReturn(buffer)
                        buffer.removeAll(keepingCapacity: buffer.count < retainCapacityThreshold)
                        if !line.isEmpty {
                            onLine(line)
                        }
                    }
                    startIndex = chunk.index(after: nlIndex)
                } else {
                    let segment = chunk[startIndex..<chunk.endIndex]
                    if !droppingOversized {
                        if buffer.count + segment.count > maxBytes {
                            let partial = trimCarriageReturn(buffer)
                            buffer.removeAll(keepingCapacity: false)
                            droppingOversized = true
                            onOversized(partial)
                        } else {
                            buffer.append(contentsOf: segment)
                        }
                    }
                    break
                }
            }
        }

        mutating func flush(onLine: (Data) -> Void) {
            guard !droppingOversized, !buffer.isEmpty else {
                buffer.removeAll(keepingCapacity: false)
                droppingOversized = false
                return
            }
            let line = trimCarriageReturn(buffer)
            buffer.removeAll(keepingCapacity: false)
            if !line.isEmpty {
                onLine(line)
            }
        }

        private func trimCarriageReturn(_ data: Data) -> Data {
            data.last == 0x0D ? data.dropLast() : data
        }
    }

    let pid: pid_t
    let processGroupID: pid_t

    private let ioQueue: DispatchQueue
    private let stateLock = NSLock()
    private var stdinFD: Int32
    private var pendingStdinByteCount = 0
    private var hasExited = false
    private var isStopping = false

    // Accessed exclusively on `ioQueue`:
    private var stdoutFD: Int32 = -1
    private var stderrFD: Int32 = -1
    private var stdoutSource: DispatchSourceRead?
    private var stderrSource: DispatchSourceRead?
    private var stdinWriteSource: DispatchSourceWrite?
    private var processSource: DispatchSourceProcess?
    private var pendingWrites: [Data] = []
    private var currentWriteOffset = 0
    private var stdoutLineBuffer = LineBuffer(
        maxBytes: StdioProcess.maxStdoutLineBytes,
        retainCapacityThreshold: 65_536
    )
    private var stderrLineBuffer = LineBuffer(
        maxBytes: StdioProcess.maxStderrLineBytes,
        retainCapacityThreshold: 8_192
    )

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

        // Make all parent pipe ends non-blocking for DispatchSource I/O.
        _ = fcntl(inPipe[1], F_SETFL, fcntl(inPipe[1], F_GETFL) | O_NONBLOCK)
        _ = fcntl(outPipe[0], F_SETFL, fcntl(outPipe[0], F_GETFL) | O_NONBLOCK)
        _ = fcntl(errPipe[0], F_SETFL, fcntl(errPipe[0], F_GETFL) | O_NONBLOCK)
        // Ignore SIGPIPE on stdin writes to an already-exiting child.
        _ = fcntl(inPipe[1], F_SETNOSIGPIPE, 1)

        self.pid = spawnedPID
        self.processGroupID = spawnedPID
        self.stdinFD = inPipe[1]
        self.stdoutFD = outPipe[0]
        self.stderrFD = errPipe[0]

        startReadersAndExitMonitor(stdoutFD: outPipe[0], stderrFD: errPipe[0])
    }

    deinit {
        closeStdinFDImmediately()
    }

    /// Enqueues `data` (expected to be newline-delimited JSON) for non-blocking FIFO writing to
    /// child stdin on `ioQueue`. Never blocks the calling thread (even on payloads > 64 KB).
    func write(_ data: Data) throws {
        guard !data.isEmpty else { return }

        stateLock.lock()
        let fd = stdinFD
        let exiting = hasExited || isStopping
        if fd < 0 || exiting {
            stateLock.unlock()
            throw SpawnError.stdinClosed
        }
        if pendingStdinByteCount + data.count > Self.maxPendingStdinBytes {
            stateLock.unlock()
            throw SpawnError.stdinBufferFull
        }
        pendingStdinByteCount += data.count
        stateLock.unlock()

        ioQueue.async { [weak self] in
            self?.enqueueAndFlushStdin(data)
        }
    }

    /// Gracefully terminates the entire process group (`SIGTERM`), followed unconditionally by
    /// `SIGKILL` to the process group after `gracePeriodSeconds` if any descendant remains alive.
    /// `processSource` retains `self` until `waitpid` reaps the child so no zombie is left behind.
    func terminate(gracePeriodSeconds: TimeInterval = 1.5) {
        stateLock.lock()
        isStopping = true
        stateLock.unlock()

        ioQueue.async { [weak self] in
            self?.closeStdinOnIOQueue()
        }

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

    /// Synchronous process-group termination and reaping for app shutdown (`applicationWillTerminate`).
    func terminateImmediatelySync() {
        stateLock.lock()
        isStopping = true
        stateLock.unlock()

        closeStdinFDImmediately()

        let pgid = processGroupID
        guard pgid > 0 else { return }
        _ = Darwin.kill(-pgid, SIGTERM)
        usleep(100_000) // 100 ms brief grace window for clean flush
        if Darwin.kill(-pgid, 0) == 0 {
            _ = Darwin.kill(-pgid, SIGKILL)
        }
        var rawStatus: Int32 = 0
        _ = Darwin.waitpid(pid, &rawStatus, WNOHANG)
    }

    // MARK: - Non-Blocking Stdin Writer (Serialized on `ioQueue`)

    private func enqueueAndFlushStdin(_ data: Data) {
        stateLock.lock()
        let closed = stdinFD < 0 || hasExited || isStopping
        stateLock.unlock()
        if closed {
            decrementPendingStdinBytes(by: data.count)
            return
        }

        pendingWrites.append(data)
        flushPendingStdinWrites()
    }

    private func flushPendingStdinWrites() {
        stateLock.lock()
        let fd = stdinFD
        let closed = fd < 0 || hasExited || isStopping
        stateLock.unlock()

        guard !closed else {
            clearPendingWritesOnIOQueue()
            return
        }

        while !pendingWrites.isEmpty {
            let chunk = pendingWrites[0]
            let remaining = chunk.count - currentWriteOffset
            if remaining <= 0 {
                pendingWrites.removeFirst()
                currentWriteOffset = 0
                continue
            }

            let written = chunk.withUnsafeBytes { rawBuffer -> Int in
                guard let base = rawBuffer.baseAddress else { return 0 }
                return Darwin.write(fd, base.advanced(by: currentWriteOffset), remaining)
            }

            if written > 0 {
                currentWriteOffset += written
                decrementPendingStdinBytes(by: written)
                if currentWriteOffset >= chunk.count {
                    pendingWrites.removeFirst()
                    currentWriteOffset = 0
                }
            } else if written < 0 {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    armStdinWriteSource(fd: fd)
                    return
                }
                // Broken pipe or closed descriptor: tear down pending writes cleanly.
                closeStdinOnIOQueue()
                return
            } else {
                break
            }
        }

        // All queued bytes written; tear down the on-demand write source so it stops firing.
        cancelStdinWriteSource()
    }

    private func armStdinWriteSource(fd: Int32) {
        guard stdinWriteSource == nil else { return }
        let source = DispatchSource.makeWriteSource(fileDescriptor: fd, queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.flushPendingStdinWrites()
        }
        stdinWriteSource = source
        source.resume()
    }

    private func cancelStdinWriteSource() {
        stdinWriteSource?.cancel()
        stdinWriteSource = nil
    }

    private func clearPendingWritesOnIOQueue() {
        cancelStdinWriteSource()
        pendingWrites.removeAll(keepingCapacity: false)
        currentWriteOffset = 0
        stateLock.lock()
        pendingStdinByteCount = 0
        stateLock.unlock()
    }

    private func decrementPendingStdinBytes(by count: Int) {
        stateLock.lock()
        pendingStdinByteCount = max(0, pendingStdinByteCount - count)
        stateLock.unlock()
    }

    private func closeStdinOnIOQueue() {
        clearPendingWritesOnIOQueue()
        closeStdinFDImmediately()
    }

    private func closeStdinFDImmediately() {
        stateLock.lock()
        let fd = stdinFD
        stdinFD = -1
        pendingStdinByteCount = 0
        stateLock.unlock()

        if fd >= 0 {
            Darwin.close(fd)
        }
    }

    // MARK: - Dispatch Sources (All Serialized on `ioQueue`)

    private func startReadersAndExitMonitor(stdoutFD: Int32, stderrFD: Int32) {
        let outSource = DispatchSource.makeReadSource(fileDescriptor: stdoutFD, queue: ioQueue)
        outSource.setEventHandler { [weak self] in
            self?.drainPipe(isStdout: true)
        }
        outSource.setCancelHandler {
            Darwin.close(stdoutFD)
        }
        self.stdoutSource = outSource
        outSource.resume()

        let errSource = DispatchSource.makeReadSource(fileDescriptor: stderrFD, queue: ioQueue)
        errSource.setEventHandler { [weak self] in
            self?.drainPipe(isStdout: false)
        }
        errSource.setCancelHandler {
            Darwin.close(stderrFD)
        }
        self.stderrSource = errSource
        errSource.resume()

        // Capture `self` strongly until `waitpid` reaps the child and cancels `processSource`.
        // This prevents zombie processes when callers drop their reference immediately after `terminate()`.
        let procSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: ioQueue)
        procSource.setEventHandler {
            self.handleProcessExit()
        }
        self.processSource = procSource
        procSource.resume()

        // Guard against the child exiting before `procSource` was resumed.
        ioQueue.async {
            self.reapIfAlreadyExited()
        }
    }

    private func drainPipe(isStdout: Bool) {
        let fd = isStdout ? stdoutFD : stderrFD
        guard fd >= 0 else { return }

        var chunk = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = Darwin.read(fd, &chunk, chunk.count)
            if count > 0 {
                let data = Data(bytes: chunk, count: count)
                if isStdout {
                    stdoutLineBuffer.append(
                        data,
                        onLine: { [onStdoutLine] line in onStdoutLine(line) },
                        onOversized: { [onStderrLine] _ in
                            onStderrLine(
                                "Dropped oversized stdout line exceeding \(Self.maxStdoutLineBytes / (1024 * 1024)) MB limit."
                            )
                        }
                    )
                } else {
                    stderrLineBuffer.append(
                        data,
                        onLine: { [onStderrLine] line in
                            onStderrLine(String(decoding: line, as: UTF8.self))
                        },
                        onOversized: { [onStderrLine] partial in
                            let text = String(decoding: partial, as: UTF8.self)
                            if !text.isEmpty {
                                onStderrLine(text + " ... (truncated)")
                            }
                        }
                    )
                }
            } else if count == 0 {
                finishPipe(isStdout: isStdout)
                return
            } else {
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    return
                }
                if errno == EINTR {
                    continue
                }
                finishPipe(isStdout: isStdout)
                return
            }
        }
    }

    private func finishPipe(isStdout: Bool) {
        if isStdout {
            stdoutLineBuffer.flush { [onStdoutLine] line in onStdoutLine(line) }
            stdoutFD = -1
            stdoutSource?.cancel()
            stdoutSource = nil
        } else {
            stderrLineBuffer.flush { [onStderrLine] line in
                onStderrLine(String(decoding: line, as: UTF8.self))
            }
            stderrFD = -1
            stderrSource?.cancel()
            stderrSource = nil
        }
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

        // Drain any remaining buffered output on stdout/stderr before delivering `onExit`
        // so the final JSON-RPC response or error line is never overtaken by exit handling.
        drainPipe(isStdout: true)
        drainPipe(isStdout: false)
        if stdoutFD >= 0 { finishPipe(isStdout: true) }
        if stderrFD >= 0 { finishPipe(isStdout: false) }

        // Cancel and nil `processSource` (releasing its strong capture of `self`).
        processSource?.cancel()
        processSource = nil
        closeStdinOnIOQueue()

        let status = Self.decodeWaitStatus(rawStatus)
        onExit(status)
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
