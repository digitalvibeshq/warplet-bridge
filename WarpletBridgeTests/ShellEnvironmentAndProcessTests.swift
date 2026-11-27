import Foundation
import Testing

@Suite("ShellEnvironment & StdioProcess")
struct ShellEnvironmentAndProcessTests {
    @Test("Trims unrelated shell secrets while preserving baseline, toolchain vars, prefixes, and server overrides")
    func trimsUnrelatedShellSecrets() {
        let shellEnv: [String: String] = [
            "PATH": "/opt/homebrew/bin:/usr/bin:/bin",
            "HOME": "/Users/tester",
            "LANG": "en_US.UTF-8",
            "HTTPS_PROXY": "http://localhost:8080",
            "NVM_DIR": "/Users/tester/.nvm",
            "PYENV_ROOT": "/Users/tester/.pyenv",
            "JAVA_HOME": "/Library/Java/Home",
            "DOCKER_HOST": "unix:///var/run/docker.sock",
            "SSH_AUTH_SOCK": "/tmp/ssh-agent.sock",
            "NPM_CONFIG_REGISTRY": "https://registry.npmjs.org",
            "MISE_DATA_DIR": "/Users/tester/.local/share/mise",
            "AWS_SECRET_ACCESS_KEY": "super-secret-aws",
            "OPENAI_API_KEY": "sk-secret-openai",
            "GITHUB_TOKEN": "ghp_secret_github",
        ]
        let serverEnv: [String: String] = [
            "LINEAR_API_KEY": "lin_api_server_specific",
            "LANG": "C",
        ]

        let sanitized = ShellEnvironment.buildSanitizedProcessEnvironment(
            shellEnv: shellEnv,
            serverEnv: serverEnv
        )

        #expect(sanitized["PATH"] == "/opt/homebrew/bin:/usr/bin:/bin")
        #expect(sanitized["HOME"] == "/Users/tester")
        #expect(sanitized["HTTPS_PROXY"] == "http://localhost:8080")
        #expect(sanitized["NVM_DIR"] == "/Users/tester/.nvm")
        #expect(sanitized["PYENV_ROOT"] == "/Users/tester/.pyenv")
        #expect(sanitized["JAVA_HOME"] == "/Library/Java/Home")
        #expect(sanitized["DOCKER_HOST"] == "unix:///var/run/docker.sock")
        #expect(sanitized["SSH_AUTH_SOCK"] == "/tmp/ssh-agent.sock")
        #expect(sanitized["NPM_CONFIG_REGISTRY"] == "https://registry.npmjs.org")
        #expect(sanitized["MISE_DATA_DIR"] == "/Users/tester/.local/share/mise")
        #expect(sanitized["LINEAR_API_KEY"] == "lin_api_server_specific")
        #expect(sanitized["LANG"] == "C")

        // Unrelated secrets from login shell rc must never leak to child servers.
        #expect(sanitized["AWS_SECRET_ACCESS_KEY"] == nil)
        #expect(sanitized["OPENAI_API_KEY"] == nil)
        #expect(sanitized["GITHUB_TOKEN"] == nil)
    }

    @Test("Drains all stdout lines before onExit and reaps child even if caller drops reference")
    func drainsStdoutBeforeExitAndReapsWithoutZombie() async throws {
        final class Recorder: @unchecked Sendable {
            private let lock = NSLock()
            var events: [String] = []
            private var exitContinuation: CheckedContinuation<StdioProcess.ExitStatus, Never>?
            private var storedExit: StdioProcess.ExitStatus?

            func record(_ event: String) {
                lock.lock()
                events.append(event)
                lock.unlock()
            }

            func recordExit(_ status: StdioProcess.ExitStatus) {
                lock.lock()
                events.append("exit:\(status.exitCode)")
                storedExit = status
                let cont = exitContinuation
                exitContinuation = nil
                lock.unlock()
                cont?.resume(returning: status)
            }

            func waitForExit() async -> StdioProcess.ExitStatus {
                await withCheckedContinuation { continuation in
                    lock.lock()
                    if let storedExit {
                        lock.unlock()
                        continuation.resume(returning: storedExit)
                    } else {
                        exitContinuation = continuation
                        lock.unlock()
                    }
                }
            }
        }

        let recorder = Recorder()

        // Spawn in an inner scope so the caller's strong reference to `StdioProcess` is immediately dropped.
        do {
            _ = try StdioProcess(
                executablePath: "/bin/sh",
                arguments: ["-c", "printf 'first\\nsecond\\nfinal'; exit 0"],
                environment: ["PATH": "/usr/bin:/bin"],
                workingDirectory: nil,
                onStdoutLine: { data in
                    recorder.record("out:" + String(decoding: data, as: UTF8.self))
                },
                onStderrLine: { line in
                    recorder.record("err:" + line)
                },
                onExit: { status in
                    recorder.recordExit(status)
                }
            )
        }

        let exitStatus = await recorder.waitForExit()
        #expect(exitStatus.isNormalZeroExit == true)
        #expect(recorder.events == ["out:first", "out:second", "out:final", "exit:0"])
    }

    @Test("Stdin writes larger than 64 KB pipe buffer never block the caller when child stops reading")
    func largeStdinWriteDoesNotBlockCaller() async throws {
        let process = try StdioProcess(
            executablePath: "/bin/sleep",
            arguments: ["5"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: nil,
            onStdoutLine: { _ in },
            onStderrLine: { _ in },
            onExit: { _ in }
        )
        defer { process.terminate(gracePeriodSeconds: 0.2) }

        // 256 KB exceeds the macOS 64 KB pipe buffer; a blocking write would stall for 5 seconds.
        let oversizedPayload = Data(repeating: 0x41, count: 256 * 1024)
        let started = ContinuousClock.now
        try process.write(oversizedPayload)
        let elapsed = started.duration(to: .now)

        #expect(elapsed < .milliseconds(500))
    }

    @Test("Fails pending JSON-RPC request immediately when child closes stdin while staying alive")
    @MainActor
    func failsImmediatelyWhenChildClosesStdin() async throws {
        // Child immediately closes stdin, signals readiness on stdout, then keeps running for 5s.
        let ready = AsyncStream<Void>.makeStream()
        let process = try StdioProcess(
            executablePath: "/bin/sh",
            arguments: ["-c", "exec <&-; echo READY; sleep 5"],
            environment: ["PATH": "/usr/bin:/bin"],
            workingDirectory: nil,
            onStdoutLine: { data in
                if String(decoding: data, as: UTF8.self) == "READY" {
                    ready.continuation.yield(())
                    ready.continuation.finish()
                }
            },
            onStderrLine: { _ in },
            onExit: { _ in }
        )
        defer { process.terminate(gracePeriodSeconds: 0.2) }

        for await _ in ready.stream { break }

        let bridge = MCPJSONRPCBridge(process: process)
        let prepared = try bridge.prepareRequest([
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list",
        ])

        let started = ContinuousClock.now
        do {
            _ = try await bridge.sendPreparedRequest(prepared, timeout: .seconds(30))
            Issue.record("Expected writeFailed error when child closed stdin")
        } catch let error as MCPBridgeError {
            let elapsed = started.duration(to: .now)
            #expect(elapsed < .seconds(2))
            if case .writeFailed = error {
                // Expected immediate broken-pipe failure.
            } else {
                Issue.record("Expected .writeFailed, got \(error)")
            }
        }
    }
}
