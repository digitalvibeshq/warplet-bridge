import Foundation

/// Parsed MCP server entry extracted from either a command line or a JSON config snippet.
struct ParsedMCPServer: Identifiable, Hashable, Sendable {
    let id: UUID
    var name: String
    var slug: String
    var command: String
    var args: [String]
    var environment: [String: String]
    var workingDirectory: String?

    init(
        id: UUID = UUID(),
        name: String,
        slug: String,
        command: String,
        args: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: String? = nil
    ) {
        self.id = id
        self.name = name
        self.slug = slug
        self.command = command
        self.args = args
        self.environment = environment
        self.workingDirectory = workingDirectory
    }

    var commandLineDisplay: String {
        MCPServerInputParser.formatCommandLine(command: command, args: args)
    }
}

/// Discovered stdio MCP server found in an existing local client config file.
struct DiscoveredMCPServer: Identifiable, Hashable, Sendable {
    let id: UUID
    let source: MCPConfigSource
    let configPath: String
    let server: ParsedMCPServer

    init(
        id: UUID = UUID(),
        source: MCPConfigSource,
        configPath: String,
        server: ParsedMCPServer
    ) {
        self.id = id
        self.source = source
        self.configPath = configPath
        self.server = server
    }
}

/// Pure parser turning either a command line or Claude Desktop / Cursor / VS Code JSON snippet into server configs.
enum MCPServerInputParser {
    private static let runnerExecutables: Set<String> = [
        "npx", "bunx", "pnpx", "uvx", "uv", "node", "nodejs",
        "python", "python3", "deno", "bun", "pnpm", "yarn", "npm", "docker", "env",
    ]

    private static let flagsTakingValue: Set<String> = [
        "-p", "--package", "--from", "--with", "--python", "--directory", "--project",
        "-e", "--env", "-v", "--volume", "-w", "--workdir", "--name", "--network",
        "-m", "-c", "--cwd",
    ]

    private static let runnerSubcommands: Set<String> = [
        "run", "exec", "x", "dlx", "tool", "uvx", "npx",
    ]

    /// Parses pasted text (either JSON config or a stdio command line) into one or more server definitions.
    static func parse(_ rawInput: String) -> [ParsedMCPServer] {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let jsonServers = parseJSONConfig(trimmed), !jsonServers.isEmpty {
            return jsonServers
        }

        if let commandServer = parseCommandLine(trimmed) {
            return [commandServer]
        }

        return []
    }

    /// Parses raw JSON data from a config file such as `claude_desktop_config.json` or `~/.cursor/mcp.json`.
    static func parseJSONConfigData(_ data: Data) -> [ParsedMCPServer] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return parseJSONConfig(text) ?? []
    }

    // MARK: - JSON Parsing

    private static func parseJSONConfig(_ input: String) -> [ParsedMCPServer]? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("\"") else {
            return nil
        }

        let candidates: [String]
        if trimmed.hasPrefix("{") {
            candidates = [trimmed, stripTrailingCommas(trimmed)]
        } else {
            let wrapped = "{\(trimmed)}"
            candidates = [wrapped, stripTrailingCommas(wrapped)]
        }

        var rootObject: [String: Any]?
        for candidate in candidates {
            if let data = candidate.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                rootObject = obj
                break
            }
        }
        guard let root = rootObject else { return nil }

        // Shape 1: { "mcpServers": { "<key>": { ... } } } (Claude Desktop / Cursor / Claude Code)
        if let map = root["mcpServers"] as? [String: Any] {
            return parseServerMap(map)
        }

        // Shape 2: { "servers": { "<key>": { ... } } } (VS Code mcp.json)
        if let map = root["servers"] as? [String: Any] {
            return parseServerMap(map)
        }

        // Shape 3: bare server object { "command": "...", "args": [...], "env": {...} }
        if root["command"] is String,
           let single = parseSingleServerObject(root, key: nil) {
            return [single]
        }

        // Shape 4: { "<key>": { "command": "...", ... } } without outer wrapper
        let mapResults = parseServerMap(root)
        return mapResults.isEmpty ? nil : mapResults
    }

    private static func parseServerMap(_ map: [String: Any]) -> [ParsedMCPServer] {
        var results: [ParsedMCPServer] = []
        for key in map.keys.sorted() {
            guard let entry = map[key] as? [String: Any],
                  let parsed = parseSingleServerObject(entry, key: key) else {
                continue
            }
            results.append(parsed)
        }
        return results
    }

    private static func parseSingleServerObject(_ obj: [String: Any], key: String?) -> ParsedMCPServer? {
        guard let rawCommand = obj["command"] as? String else {
            return nil
        }
        let trimmedCommand = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedCommand.isEmpty else {
            return nil
        }

        let command: String
        let args: [String]
        if let rawArgs = obj["args"] as? [Any] {
            command = trimmedCommand
            args = rawArgs.compactMap { stringifyScalar($0) }
        } else {
            let tokens = tokenizeCommandLine(trimmedCommand)
            guard let first = tokens.first else { return nil }
            command = first
            args = Array(tokens.dropFirst())
        }

        var environment: [String: String] = [:]
        if let rawEnv = obj["env"] as? [String: Any] {
            for (envKey, envValue) in rawEnv {
                let cleanKey = envKey.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanKey.isEmpty, let stringValue = stringifyScalar(envValue) {
                    environment[cleanKey] = stringValue
                }
            }
        }

        let rawCwd = (obj["cwd"] as? String) ?? (obj["workingDirectory"] as? String)
        let cwd = rawCwd?.trimmingCharacters(in: .whitespacesAndNewlines)
        let workingDirectory = (cwd?.isEmpty == false) ? cwd : nil

        let derivedName: String
        let slugSeed: String
        if let key, !key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            derivedName = humanizeName(from: key)
            slugSeed = key
        } else {
            derivedName = deriveName(command: command, args: args)
            slugSeed = derivedName
        }

        return ParsedMCPServer(
            name: derivedName,
            slug: MCPServerConfig.makeSlug(from: slugSeed),
            command: command,
            args: args,
            environment: environment,
            workingDirectory: workingDirectory
        )
    }

    private static func stringifyScalar(_ value: Any) -> String? {
        if let string = value as? String {
            return string
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        return nil
    }

    /// Strips trailing commas before `}` or `]` outside of string literals so hand-edited snippets parse cleanly.
    private static func stripTrailingCommas(_ input: String) -> String {
        let chars = Array(input)
        var output: [Character] = []
        var inString = false
        var escaped = false
        var i = 0

        while i < chars.count {
            let c = chars[i]
            if inString {
                output.append(c)
                if escaped {
                    escaped = false
                } else if c == "\\" {
                    escaped = true
                } else if c == "\"" {
                    inString = false
                }
                i += 1
                continue
            }

            if c == "\"" {
                inString = true
                output.append(c)
                i += 1
                continue
            }

            if c == "," {
                var lookahead = i + 1
                while lookahead < chars.count && chars[lookahead].isWhitespace {
                    lookahead += 1
                }
                if lookahead < chars.count && (chars[lookahead] == "}" || chars[lookahead] == "]") {
                    i += 1
                    continue
                }
            }

            output.append(c)
            i += 1
        }

        return String(output)
    }

    // MARK: - Codex TOML Parsing

    /// Parses `[mcp_servers.<name>]` and `[mcp_servers.<name>.env]` tables from Codex `config.toml`.
    /// Supports the TOML subset Codex writes: strings, arrays, and inline tables. Multi-line strings are skipped.
    static func parseCodexTOMLData(_ data: Data) -> [ParsedMCPServer] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }

        var servers: [String: [String: Any]] = [:]
        var currentServer: String?
        var inEnvTable = false
        var pending = ""
        var multilineDelimiter: String?

        for rawLine in text.components(separatedBy: .newlines) {
            if let delimiter = multilineDelimiter {
                if rawLine.contains(delimiter) { multilineDelimiter = nil }
                continue
            }
            // A single `"""` or `'''` on a line opens a multi-line string that closes on a later line.
            if let delimiter = ["\"\"\"", "'''"].first(where: { rawLine.components(separatedBy: $0).count == 2 }) {
                multilineDelimiter = delimiter
                continue
            }

            let line = pending + " " + stripTOMLComment(rawLine)
            // Arrays and inline tables may span lines; accumulate until brackets balance.
            guard isTOMLBalanced(line) else {
                pending = line
                continue
            }
            pending = ""

            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }

            if trimmed.hasPrefix("[") {
                currentServer = nil
                guard !trimmed.hasPrefix("[["), trimmed.hasSuffix("]") else { continue }
                let path = splitTOMLKeyPath(String(trimmed.dropFirst().dropLast()))
                guard path.first == "mcp_servers",
                      path.count == 2 || (path.count == 3 && path[2] == "env") else {
                    continue
                }
                currentServer = path[1]
                inEnvTable = path.count == 3
                servers[path[1]] = servers[path[1]] ?? [:]
                continue
            }

            guard let server = currentServer,
                  let eq = indexOutsideTOMLStrings(of: "=", in: Substring(trimmed)) else {
                continue
            }
            let key = splitTOMLKeyPath(String(trimmed[..<eq])).joined(separator: ".")
            var valueText = trimmed[trimmed.index(after: eq)...]
            guard let value = parseTOMLValue(&valueText) else { continue }

            if inEnvTable {
                var env = servers[server]?["env"] as? [String: Any] ?? [:]
                env[key] = value
                servers[server]?["env"] = env
            } else {
                servers[server]?[key] = value
            }
        }

        return parseServerMap(servers)
    }

    private static func parseTOMLValue(_ s: inout Substring) -> Any? {
        s = s.drop(while: \.isWhitespace)
        guard let first = s.first else { return nil }

        switch first {
        case "\"", "'":
            return parseTOMLString(&s)
        case "[":
            s.removeFirst()
            var items: [Any] = []
            while true {
                s = s.drop(while: \.isWhitespace)
                if s.first == "]" {
                    s.removeFirst()
                    return items
                }
                guard let item = parseTOMLValue(&s) else { return nil }
                items.append(item)
                s = s.drop(while: \.isWhitespace)
                if s.first == "," { s.removeFirst() }
            }
        case "{":
            s.removeFirst()
            var table: [String: Any] = [:]
            while true {
                s = s.drop(while: \.isWhitespace)
                if s.first == "}" {
                    s.removeFirst()
                    return table
                }
                guard let eq = indexOutsideTOMLStrings(of: "=", in: s) else { return nil }
                let key = splitTOMLKeyPath(String(s[..<eq])).joined(separator: ".")
                s = s[s.index(after: eq)...]
                guard let value = parseTOMLValue(&s) else { return nil }
                table[key] = value
                s = s.drop(while: \.isWhitespace)
                if s.first == "," { s.removeFirst() }
            }
        default:
            // Bare scalar (number, bool, date) kept as its literal text.
            let end = s.firstIndex { $0 == "," || $0 == "]" || $0 == "}" } ?? s.endIndex
            let raw = s[..<end].trimmingCharacters(in: .whitespaces)
            s = s[end...]
            return raw.isEmpty ? nil : raw
        }
    }

    private static func parseTOMLString(_ s: inout Substring) -> String? {
        guard let quote = s.popFirst() else { return nil }
        var result = ""
        while let c = s.popFirst() {
            if c == quote { return result }
            // Literal ('...') strings have no escapes.
            guard quote == "\"", c == "\\", let escaped = s.popFirst() else {
                result.append(c)
                continue
            }
            switch escaped {
            case "n": result.append("\n")
            case "t": result.append("\t")
            case "r": result.append("\r")
            case "u", "U":
                let length = escaped == "u" ? 4 : 8
                let hex = s.prefix(length)
                s = s.dropFirst(length)
                if let code = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(code) {
                    result.unicodeScalars.append(scalar)
                }
            default: result.append(escaped)
            }
        }
        return nil
    }

    /// Splits a dotted TOML key (`mcp_servers."my server".env`) into unquoted segments.
    private static func splitTOMLKeyPath(_ raw: String) -> [String] {
        var segments: [String] = []
        var rest = Substring(raw)
        while true {
            rest = rest.drop(while: \.isWhitespace)
            if rest.first == "\"" || rest.first == "'" {
                segments.append(parseTOMLString(&rest) ?? "")
                rest = rest.drop(while: \.isWhitespace)
            } else {
                let end = rest.firstIndex(of: ".") ?? rest.endIndex
                segments.append(rest[..<end].trimmingCharacters(in: .whitespaces))
                rest = rest[end...]
            }
            guard rest.first == "." else { return segments }
            rest.removeFirst()
        }
    }

    private static func stripTOMLComment(_ line: String) -> String {
        guard let hash = indexOutsideTOMLStrings(of: "#", in: Substring(line)) else { return line }
        return String(line[..<hash])
    }

    private static func isTOMLBalanced(_ line: String) -> Bool {
        var depth = 0
        forEachCharOutsideTOMLStrings(in: Substring(line)) { c, _ in
            if c == "[" || c == "{" { depth += 1 }
            if c == "]" || c == "}" { depth -= 1 }
            return false
        }
        return depth <= 0
    }

    private static func indexOutsideTOMLStrings(of target: Character, in s: Substring) -> Substring.Index? {
        var found: Substring.Index?
        forEachCharOutsideTOMLStrings(in: s) { c, index in
            if c == target { found = index }
            return found != nil
        }
        return found
    }

    /// Calls `body` for each character outside quoted strings until it returns `true`.
    private static func forEachCharOutsideTOMLStrings(
        in s: Substring,
        _ body: (Character, Substring.Index) -> Bool
    ) {
        var quote: Character?
        var escaped = false
        var index = s.startIndex
        while index < s.endIndex {
            let c = s[index]
            if let open = quote {
                if escaped {
                    escaped = false
                } else if open == "\"" && c == "\\" {
                    escaped = true
                } else if c == open {
                    quote = nil
                }
            } else if c == "\"" || c == "'" {
                quote = c
            } else if body(c, index) {
                return
            }
            index = s.index(after: index)
        }
    }

    // MARK: - Command Line Parsing

    private static func parseCommandLine(_ input: String) -> ParsedMCPServer? {
        // Collapse shell line continuations (`\` + newline) and trim optional leading `$ `.
        var normalized = input
            .replacingOccurrences(of: "\\\r\n", with: " ")
            .replacingOccurrences(of: "\\\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        if normalized.hasPrefix("$ ") {
            normalized = String(normalized.dropFirst(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let tokens = tokenizeCommandLine(normalized)
        guard !tokens.isEmpty else { return nil }

        // Extract leading inline `KEY=VALUE` assignments before the executable.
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

    /// Shell-style tokenizer supporting single quotes, double quotes, and backslash escapes.
    static func tokenizeCommandLine(_ input: String) -> [String] {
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

    /// Formats `args` into a shell-quoted string that round-trips through `tokenizeCommandLine`.
    static func formatArguments(_ args: [String]) -> String {
        args
            .filter { !$0.isEmpty }
            .map(shellQuoteIfNeeded)
            .joined(separator: " ")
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

    // MARK: - Name Derivation

    private static func deriveName(command: String, args: [String]) -> String {
        let baseExecutable = URL(fileURLWithPath: command).lastPathComponent.lowercased()

        if runnerExecutables.contains(baseExecutable) {
            if let target = extractTargetPackageOrScript(from: args) {
                return humanizeName(from: cleanPackageName(target))
            }
        }

        return humanizeName(from: cleanPackageName(baseExecutable))
    }

    private static func extractTargetPackageOrScript(from args: [String]) -> String? {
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

    private static func cleanPackageName(_ raw: String) -> String {
        var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)

        // Handle scoped npm packages:
        // `@playwright/mcp@latest` -> `playwright`
        // `@modelcontextprotocol/server-everything@latest` -> `everything`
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

        // Strip version suffix (`@latest`, `@1.2.3`)
        if let atIndex = value.firstIndex(of: "@"), atIndex != value.startIndex {
            value = String(value[..<atIndex])
        }

        // Strip common script extensions
        for ext in [".js", ".mjs", ".cjs", ".ts", ".mts", ".py", ".sh"] {
            if value.lowercased().hasSuffix(ext) {
                value = String(value.dropLast(ext.count))
                break
            }
        }

        // Strip common MCP package prefixes so `server-everything` -> `everything`
        let lower = value.lowercased()
        for prefix in ["mcp-server-", "mcp_server_", "server-", "server_", "mcp-", "mcp_"] {
            if lower.hasPrefix(prefix), value.count > prefix.count {
                value = String(value.dropFirst(prefix.count))
                break
            }
        }

        // Strip common MCP package suffixes so `notebooklm-mcp` -> `notebooklm`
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

    private static func humanizeName(from raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var parts = trimmed
            .split { $0 == "-" || $0 == "_" || $0 == " " || $0 == "." }
            .map(String.init)
        guard !parts.isEmpty else { return trimmed }

        // Strip trailing redundant `mcp` / `server` words when there is a meaningful stem.
        while parts.count > 1,
              let last = parts.last?.lowercased(),
              last == "mcp" || last == "server" {
            parts.removeLast()
        }

        return parts.map { token -> String in
            if let known = knownDisplayNames[token.lowercased()] {
                return known
            }
            // Preserve existing mixed-case or acronyms like "GitHub" or "SQLite"
            let hasUppercase = token.contains { $0.isUppercase }
            if hasUppercase {
                return token
            }
            return token.prefix(1).uppercased() + token.dropFirst()
        }.joined(separator: " ")
    }
}
