import Foundation

/// Resolves and caches the user's login shell environment so `npx`, `uvx`, Homebrew,
/// `mise`, `nvm`, and other CLI tools are found on `PATH` when launched from a GUI app.
actor ShellEnvironment {
    static let shared = ShellEnvironment()

    private var cachedEnvironment: [String: String]?

    func environment() async -> [String: String] {
        if let cachedEnvironment {
            return cachedEnvironment
        }
        let hydrated = await Task.detached(priority: .userInitiated) {
            Self.loadLoginShellEnvironment()
        }.value
        cachedEnvironment = hydrated
        return hydrated
    }

    func refresh() async -> [String: String] {
        cachedEnvironment = nil
        return await environment()
    }

    private static func loadLoginShellEnvironment() -> [String: String] {
        var fallback = ProcessInfo.processInfo.environment
        let defaultExtraPaths = [
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.local/bin",
            "\(NSHomeDirectory())/.local/share/mise/shims",
            "\(NSHomeDirectory())/.nvm/current/bin",
            "\(NSHomeDirectory())/.volta/bin",
        ]

        let shellPath = fallback["SHELL"].flatMap { $0.isEmpty ? nil : $0 } ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = ["-l", "-i", "-c", "env -0"]

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            if process.terminationStatus == 0, !data.isEmpty {
                let parsed = parseNullDelimitedEnv(data)
                if !parsed.isEmpty {
                    return ensureCommonPaths(in: parsed, extraPaths: defaultExtraPaths)
                }
            }
        } catch {
            // Fall through to non-interactive login shell or inherited environment.
        }

        // Retry without `-i` in case user's interactive rc printed escape codes or exited.
        let nonInteractive = Process()
        nonInteractive.executableURL = URL(fileURLWithPath: shellPath)
        nonInteractive.arguments = ["-l", "-c", "env -0"]
        let pipe2 = Pipe()
        nonInteractive.standardOutput = pipe2
        nonInteractive.standardError = FileHandle.nullDevice
        nonInteractive.standardInput = FileHandle.nullDevice

        do {
            try nonInteractive.run()
            let data = pipe2.fileHandleForReading.readDataToEndOfFile()
            nonInteractive.waitUntilExit()
            if nonInteractive.terminationStatus == 0, !data.isEmpty {
                let parsed = parseNullDelimitedEnv(data)
                if !parsed.isEmpty {
                    return ensureCommonPaths(in: parsed, extraPaths: defaultExtraPaths)
                }
            }
        } catch {
            // Fall back to process environment augmented with common tool paths.
        }

        fallback = ensureCommonPaths(in: fallback, extraPaths: defaultExtraPaths)
        return fallback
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
        for candidate in extraPaths where !merged.contains(candidate) {
            if FileManager.default.fileExists(atPath: candidate) {
                merged.append(candidate)
            }
        }
        result["PATH"] = merged.joined(separator: ":")
        return result
    }
}
