import Foundation

/// Pure JSON and Codex TOML configuration parsers producing `ParsedMCPServer` entries.
enum MCPConfigParsers {
    // MARK: - JSON Parsing

    static func parseJSONConfig(_ input: String) -> [ParsedMCPServer]? {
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

    static func parseJSONConfigData(_ data: Data) -> [ParsedMCPServer] {
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return parseJSONConfig(text) ?? []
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
            args = rawArgs.compactMap(stringifyScalar)
        } else {
            let tokens = ShellCommandTokenizer.tokenize(trimmedCommand)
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
            derivedName = ShellCommandTokenizer.humanizeName(from: key)
            slugSeed = key
        } else {
            derivedName = ShellCommandTokenizer.deriveName(command: command, args: args)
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
            if let delimiter = ["\"\"\"", "'''"].first(where: { rawLine.components(separatedBy: $0).count == 2 }) {
                multilineDelimiter = delimiter
                continue
            }

            let line = pending + " " + stripTOMLComment(rawLine)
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
}
