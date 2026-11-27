import Foundation

/// Resolves and caches the user's login shell environment so `npx`, `uvx`, Homebrew,
/// `mise`, `nvm`, and other CLI tools are found on `PATH` when launched from a GUI app.
actor ShellEnvironment {
    private static let cacheTTL: TimeInterval = 300
    private static let shellTimeoutSeconds: TimeInterval = 5
    private static let missRefreshCooldown: TimeInterval = 5

    /// Minimal set of shell environment keys inherited by spawned MCP servers:
    /// baseline OS/locale, XDG, TLS/proxy, and common developer toolchain variables.
    /// Avoids leaking unrelated API keys or tokens exported in shell rc files;
    /// per-server secrets are supplied explicitly via `MCPServerConfig.environment`.
    static let allowedInheritedKeys: Set<String> = [
        // Baseline OS & locale
        "PATH",
        "HOME",
        "USER",
        "LOGNAME",
        "SHELL",
        "TMPDIR",
        "LANG",
        "LC_ALL",
        "LC_CTYPE",
        "TERM",
        "NO_COLOR",
        // XDG directories
        "XDG_CONFIG_HOME",
        "XDG_DATA_HOME",
        "XDG_CACHE_HOME",
        "XDG_STATE_HOME",
        // TLS & HTTP proxy
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
        "NODE_EXTRA_CA_CERTS",
        "HTTP_PROXY",
        "HTTPS_PROXY",
        "NO_PROXY",
        "http_proxy",
        "https_proxy",
        "no_proxy",
        // Common developer toolchains & runtime sockets
        "NVM_DIR",
        "PYENV_ROOT",
        "JAVA_HOME",
        "DOCKER_HOST",
        "SSH_AUTH_SOCK",
        "VOLTA_HOME",
        "PNPM_HOME",
        "BUN_INSTALL",
        "DENO_DIR",
        "CARGO_HOME",
        "RUSTUP_HOME",
        "GOPATH",
        "GOROOT",
        "VIRTUAL_ENV",
        "UV_CACHE_DIR",
        "UV_PYTHON_INSTALL_DIR",
        "ASDF_DIR",
        "ASDF_DATA_DIR",
        "FNM_DIR",
        "RBENV_ROOT",
        "HOMEBREW_PREFIX",
        "HOMEBREW_CELLAR",
        "HOMEBREW_REPOSITORY",
    ]

    /// Safe variable-name prefixes inherited from the login shell (e.g. npm/mise settings).
    static let allowedInheritedPrefixes: [String] = [
        "NPM_CONFIG_",
        "npm_config_",
        "MISE_",
    ]

    private var cachedEnvironment: [String: String]?
    private var cachedAt: Date?
    private var inFlightLoad: Task<[String: String], Never>?

    func environment(forceRefresh: Bool = false) async -> [String: String] {
        let now = Date()
        if !forceRefresh,
           let cachedEnvironment,
           let cachedAt,
           now.timeIntervalSince(cachedAt) < Self.cacheTTL {
            return cachedEnvironment
        }

        if let inFlightLoad {
            return await inFlightLoad.value
        }

        let task = Task.detached(priority: .userInitiated) {
            Self.loadLoginShellEnvironment()
        }
        inFlightLoad = task
        let hydrated = await task.value
        inFlightLoad = nil
        cachedEnvironment = hydrated
        cachedAt = Date()
        return hydrated
    }

    /// Builds a trimmed child process environment from the hydrated shell environment plus the
    /// server's explicit environment overrides.
    func sanitizedProcessEnvironment(merging serverEnv: [String: String]) async -> [String: String] {
        let shellEnv = await environment()
        return Self.buildSanitizedProcessEnvironment(shellEnv: shellEnv, serverEnv: serverEnv)
    }

    /// Pure helper suitable for unit testing: filters `shellEnv` to allowed keys/prefixes,
    /// ensures baseline `HOME`/`PATH`, then applies `serverEnv` overrides.
    static func buildSanitizedProcessEnvironment(
        shellEnv: [String: String],
        serverEnv: [String: String]
    ) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in shellEnv where !value.isEmpty {
            if isAllowedInheritedKey(key) {
                result[key] = value
            }
        }
        if result["HOME"] == nil {
            result["HOME"] = NSHomeDirectory()
        }
        if result["PATH"] == nil {
            result["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        }
        for (key, value) in serverEnv {
            result[key] = value
        }
        return result
    }

    static func isAllowedInheritedKey(_ key: String) -> Bool {
        if allowedInheritedKeys.contains(key) {
            return true
        }
        return allowedInheritedPrefixes.contains { key.hasPrefix($0) }
    }

    /// Resolves `command` to an executable file path using the hydrated login shell `PATH`.
    /// If not found in a stale cache, refreshes once so newly installed tools are picked up without relaunch.
    func resolveExecutable(_ command: String, extraPATH: String? = nil) async -> ExecutableLookup {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .notFound(command: "")
        }

        let env = await environment()
        let pathValue = extraPATH ?? env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"

        let initial = await Task.detached(priority: .userInitiated) {
            Self.findExecutable(trimmed, pathValue: pathValue)
        }.value

        if case .found = initial {
            return initial
        }

        // If `command` wasn't found and we didn't specify an explicit override PATH,
        // refresh the shell environment once (respecting a short cooldown) to pick up newly installed tools.
        if extraPATH == nil,
           let cachedAt,
           Date().timeIntervalSince(cachedAt) >= Self.missRefreshCooldown {
            let refreshedEnv = await environment(forceRefresh: true)
            let refreshedPath = refreshedEnv["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
            return await Task.detached(priority: .userInitiated) {
                Self.findExecutable(trimmed, pathValue: refreshedPath)
            }.value
        }

        return initial
    }

    private static func findExecutable(_ command: String, pathValue: String) -> ExecutableLookup {
        let fileManager = FileManager.default

        if command.contains("/") {
            let expanded = (command as NSString).expandingTildeInPath
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: expanded, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: expanded) {
                return .found(path: expanded)
            }
            return .notFound(command: command)
        }

        for dir in pathValue.split(separator: ":") {
            let dirPath = String(dir)
            guard !dirPath.isEmpty else { continue }
            let candidate = (dirPath as NSString).appendingPathComponent(command)
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory),
               !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return .found(path: candidate)
            }
        }

        return .notFound(command: command)
    }

    private static func loadLoginShellEnvironment() -> [String: String] {
        let fallback = ProcessInfo.processInfo.environment
        let extraPaths = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.local/share/mise/shims",
            "\(NSHomeDirectory())/.nvm/current/bin",
            "\(NSHomeDirectory())/.volta/bin",
        ]

        let shellPath = fallback["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        // Try interactive login shell first (with a strict 5s timeout and /dev/null stdin) so
        // zsh/bash users pick up PATH entries configured in ~/.zshrc or ~/.bashrc (nvm, mise, pyenv),
        // falling back to non-interactive login shell if interactive rc hangs or fails.
        let base = runWithTimeout(shell: shellPath, args: ["-l", "-i", "-c", "env -0"], timeout: shellTimeoutSeconds)
            ?? runWithTimeout(shell: shellPath, args: ["-l", "-c", "env -0"], timeout: shellTimeoutSeconds)
            ?? fallback

        return ensureCommonPaths(in: base, extraPaths: extraPaths)
    }

    private static func runWithTimeout(
        shell: String,
        args: [String],
        timeout: TimeInterval
    ) -> [String: String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = args
        var probeEnv = ProcessInfo.processInfo.environment
        probeEnv["TERM"] = "dumb"
        process.environment = probeEnv

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        let exitSemaphore = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            exitSemaphore.signal()
        }

        do {
            try process.run()
        } catch {
            return nil
        }

        // Read stdout concurrently so a large environment never blocks the pipe buffer.
        final class DataBox: @unchecked Sendable {
            var data = Data()
        }
        let box = DataBox()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            box.data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        let timedOut = exitSemaphore.wait(timeout: .now() + timeout) == .timedOut
        if timedOut {
            process.terminate()
            let pid = process.processIdentifier
            if pid > 0 {
                _ = kill(pid, SIGKILL)
            }
            try? stdoutPipe.fileHandleForReading.close()
            _ = exitSemaphore.wait(timeout: .now() + 1)
            return nil
        }

        _ = readGroup.wait(timeout: .now() + 1)
        guard process.terminationStatus == 0, !box.data.isEmpty else {
            return nil
        }
        let parsed = parseNullDelimitedEnv(box.data)
        return parsed.isEmpty ? nil : parsed
    }

    private static func parseNullDelimitedEnv(_ data: Data) -> [String: String] {
        var env: [String: String] = [:]
        for entry in data.split(separator: 0) {
            guard let string = String(data: entry, encoding: .utf8),
                  let equalsIndex = string.firstIndex(of: "=") else {
                continue
            }
            let key = String(string[..<equalsIndex])
            let value = String(string[string.index(after: equalsIndex)...])
            if !key.isEmpty, !key.contains("\n") {
                env[key] = value
            }
        }
        return env
    }

    private static func ensureCommonPaths(in env: [String: String], extraPaths: [String]) -> [String: String] {
        var result = env
        let existing = (result["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
            .split(separator: ":")
            .map(String.init)
        var merged = existing
        for path in extraPaths where !merged.contains(path) {
            merged.append(path)
        }
        result["PATH"] = merged.joined(separator: ":")
        return result
    }
}
