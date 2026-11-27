import Foundation

/// Resolves and caches the user's login shell environment so `npx`, `uvx`, Homebrew,
/// `mise`, `nvm`, and other CLI tools are found on `PATH` when launched from a GUI app.
actor ShellEnvironment {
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

    /// Resolves `command` to an executable file path using the hydrated login shell `PATH`.
    func resolveExecutable(_ command: String, extraPATH: String? = nil) async -> ExecutableLookup {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .notFound(command: "")
        }

        let env = await environment()
        let pathValue = extraPATH ?? env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"

        return await Task.detached(priority: .userInitiated) {
            Self.findExecutable(trimmed, pathValue: pathValue)
        }.value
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
        let base = run(shell: shellPath, args: ["-l", "-i", "-c", "env -0"])
            ?? run(shell: shellPath, args: ["-l", "-c", "env -0"])
            ?? fallback

        return ensureCommonPaths(in: base, extraPaths: extraPaths)
    }

    private static func run(shell: String, args: [String]) -> [String: String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        process.arguments = args

        let stdoutPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
            let data = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0, !data.isEmpty else {
                return nil
            }
            let parsed = parseNullDelimitedEnv(data)
            return parsed.isEmpty ? nil : parsed
        } catch {
            return nil
        }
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
