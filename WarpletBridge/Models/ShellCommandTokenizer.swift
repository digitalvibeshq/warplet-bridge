import Foundation

/// Pure shell command-line tokenizer, formatter, package-argument extractor, and server name humanizer.
enum ShellCommandTokenizer {
    static let runnerExecutables: Set<String> = [
        "npx", "bunx", "pnpx", "uvx", "uv", "node", "nodejs",
        "python", "python3", "deno", "bun", "pnpm", "yarn", "npm", "docker", "env",
    ]

    static let flagsTakingValue: Set<String> = [
        "-p", "--package", "--from", "--with", "--python", "--directory", "--project",
        "-e", "--env", "-v", "--volume", "-w", "--workdir", "--name", "--network",
        "-m", "-c", "--cwd", "--registry", "--userconfig", "--cache",
    ]

    static let runnerSubcommands: Set<String> = [
        "run", "exec", "x", "dlx", "tool", "uvx", "npx",
    ]

    /// Shell-style tokenizer supporting single quotes, double quotes, and backslash escapes.
    static func tokenize(_ input: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var hasToken = false
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaped = false

        for char in input {
            if escaped {
                current.append(char)
                hasToken = true
                escaped = false
                continue
            }

            if inSingleQuote {
                if char == "'" {
                    inSingleQuote = false
                } else {
                    current.append(char)
                }
                hasToken = true
                continue
            }

            if inDoubleQuote {
                if char == "\"" {
                    inDoubleQuote = false
                } else if char == "\\" {
                    escaped = true
                } else {
                    current.append(char)
                }
                hasToken = true
                continue
            }

            if char == "\\" {
                escaped = true
                hasToken = true
            } else if char == "'" {
                inSingleQuote = true
                hasToken = true
            } else if char == "\"" {
                inDoubleQuote = true
                hasToken = true
            } else if char.isWhitespace {
                if hasToken {
                    tokens.append(current)
                    current = ""
                    hasToken = false
                }
            } else {
                current.append(char)
                hasToken = true
            }
        }

        if hasToken {
            tokens.append(current)
        }

        return tokens
    }

    /// Formats `command` and `args` back into a copyable shell command line.
    static func formatCommandLine(command: String, args: [String]) -> String {
        let all = [command] + args
        return all
            .filter { !$0.isEmpty }
            .map(shellQuoteIfNeeded)
            .joined(separator: " ")
    }

    /// Formats `args` into a shell-quoted string that round-trips through `tokenize`.
    static func formatArguments(_ args: [String]) -> String {
        args
            .filter { !$0.isEmpty }
            .map(shellQuoteIfNeeded)
            .joined(separator: " ")
    }

    /// Parses a single shell command line (with optional `$ ` prefix, line continuations, and inline `KEY=VAL` env vars).
    static func parseCommandLine(_ input: String) -> ParsedMCPServer? {
        var normalized = input
            .replacingOccurrences(of: "\\\r\n", with: " ")
            .replacingOccurrences(of: "\\\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if normalized.hasPrefix("$ ") {
            normalized = String(normalized.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let tokens = tokenize(normalized)
        guard !tokens.isEmpty else { return nil }

        var environment: [String: String] = [:]
        var index = 0
        while index < tokens.count, let (key, value) = parseEnvAssignment(tokens[index]) {
            environment[key] = value
            index += 1
        }

        guard index < tokens.count else { return nil }
        let command = tokens[index]
        let args = Array(tokens[(index + 1)...])
        let name = deriveName(command: command, args: args)

        return ParsedMCPServer(
            name: name,
            slug: MCPServerConfig.makeSlug(from: name),
            command: command,
            args: args,
            environment: environment,
            workingDirectory: nil
        )
    }

    /// Extracts the primary target package or script argument from runner arguments (`npx -y @playwright/mcp`).
    static func extractTargetPackageOrScript(from args: [String]) -> String? {
        var index = 0
        while index < args.count {
            let arg = args[index]
            if arg == "--" {
                let next = index + 1
                return next < args.count ? args[next] : nil
            }
            if flagsTakingValue.contains(arg) {
                index += 2
                continue
            }
            if arg.hasPrefix("-") {
                index += 1
                continue
            }
            if runnerSubcommands.contains(arg.lowercased()) {
                index += 1
                continue
            }
            return arg
        }
        return nil
    }

    static func deriveName(command: String, args: [String]) -> String {
        let baseExecutable = URL(fileURLWithPath: command).lastPathComponent.lowercased()

        if runnerExecutables.contains(baseExecutable),
           let target = extractTargetPackageOrScript(from: args) {
            return humanizeName(from: cleanPackageName(target))
        }

        return humanizeName(from: cleanPackageName(baseExecutable))
    }

    static func cleanPackageName(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        if value.hasPrefix("@"), let slash = value.firstIndex(of: "/") {
            let scope = String(value[value.index(after: value.startIndex)..<slash])
            var pkg = String(value[value.index(after: slash)...])
            if let atIndex = pkg.firstIndex(of: "@") {
                pkg = String(pkg[..<atIndex])
            }
            let genericPackageNames: Set<String> = ["mcp", "mcp-server", "mcp_server", "server"]
            value = genericPackageNames.contains(pkg.lowercased()) ? scope : pkg
        } else if value.contains("/") {
            value = URL(fileURLWithPath: value).lastPathComponent
        }

        if let atIndex = value.firstIndex(of: "@"), atIndex != value.startIndex {
            value = String(value[..<atIndex])
        }

        for ext in [".js", ".mjs", ".cjs", ".ts", ".mts", ".py", ".sh"] {
            if value.lowercased().hasSuffix(ext) {
                value = String(value.dropLast(ext.count))
                break
            }
        }

        let lower = value.lowercased()
        for prefix in ["mcp-server-", "mcp_server_", "server-", "server_", "mcp-", "mcp_"] {
            if lower.hasPrefix(prefix), value.count > prefix.count {
                value = String(value.dropFirst(prefix.count))
                break
            }
        }

        let lowerAfterPrefix = value.lowercased()
        for suffix in ["-mcp-server", "_mcp_server", "-mcp", "_mcp", "-server", "_server"] {
            if lowerAfterPrefix.hasSuffix(suffix), value.count > suffix.count {
                value = String(value.dropLast(suffix.count))
                break
            }
        }

        return value
    }

    private static let knownDisplayNames: [String: String] = [
        "notebooklm": "NotebookLM",
        "safaridriver": "Safari Driver",
        "github": "GitHub",
        "gitlab": "GitLab",
        "sqlite": "SQLite",
        "postgres": "PostgreSQL",
        "postgresql": "PostgreSQL",
        "openai": "OpenAI",
        "chatgpt": "ChatGPT",
        "devonthink": "DEVONthink",
        "xcode": "Xcode",
        "macos": "macOS",
        "ios": "iOS",
        "api": "API",
        "sql": "SQL",
        "cli": "CLI",
        "ai": "AI",
        "llm": "LLM",
        "http": "HTTP",
        "url": "URL",
        "mcp": "MCP",
    ]

    static func humanizeName(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var parts = trimmed
            .split { $0 == "-" || $0 == "_" || $0 == " " || $0 == "." }
            .map(String.init)
        guard !parts.isEmpty else { return trimmed }

        while parts.count > 1,
              let last = parts.last?.lowercased(),
              last == "mcp" || last == "server" {
            parts.removeLast()
        }

        return parts.map { token -> String in
            if let known = knownDisplayNames[token.lowercased()] {
                return known
            }
            if token.contains(where: \.isUppercase) {
                return token
            }
            return token.prefix(1).uppercased() + token.dropFirst()
        }.joined(separator: " ")
    }

    private static func shellQuoteIfNeeded(_ token: String) -> String {
        let needsQuoting = token.contains { ch in
            ch.isWhitespace || ch == "\"" || ch == "'" || ch == "\\" || ch == "$"
        }
        guard needsQuoting else { return token }
        let escaped = token
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private static func parseEnvAssignment(_ token: String) -> (String, String)? {
        guard let eqIndex = token.firstIndex(of: "=") else { return nil }
        let key = String(token[..<eqIndex])
        guard !key.isEmpty,
              let first = key.unicodeScalars.first,
              CharacterSet.letters.contains(first) || first == "_",
              key.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) || $0 == "_" }) else {
            return nil
        }
        let value = String(token[token.index(after: eqIndex)...])
        return (key, value)
    }
}
