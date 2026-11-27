import Foundation

/// Parsed MCP server entry extracted from either a command line or a JSON/TOML config snippet.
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
        ShellCommandTokenizer.formatCommandLine(command: command, args: args)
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

/// Facade turning pasted text (JSON config or shell command line) or config files into `ParsedMCPServer` entries.
enum MCPServerInputParser {
    /// Parses pasted text (either JSON config or a stdio command line) into one or more server definitions.
    static func parse(_ rawInput: String) -> [ParsedMCPServer] {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        if let jsonServers = MCPConfigParsers.parseJSONConfig(trimmed), !jsonServers.isEmpty {
            return jsonServers
        }

        if let commandServer = ShellCommandTokenizer.parseCommandLine(trimmed) {
            return [commandServer]
        }

        return []
    }

    /// Parses raw JSON data from a config file such as `claude_desktop_config.json` or `~/.cursor/mcp.json`.
    static func parseJSONConfigData(_ data: Data) -> [ParsedMCPServer] {
        MCPConfigParsers.parseJSONConfigData(data)
    }

    /// Parses `[mcp_servers.<name>]` and `[mcp_servers.<name>.env]` tables from Codex `config.toml`.
    static func parseCodexTOMLData(_ data: Data) -> [ParsedMCPServer] {
        MCPConfigParsers.parseCodexTOMLData(data)
    }

    /// Shell-style tokenizer supporting single quotes, double quotes, and backslash escapes.
    static func tokenizeCommandLine(_ input: String) -> [String] {
        ShellCommandTokenizer.tokenize(input)
    }

    /// Formats `command` and `args` back into a copyable shell command line.
    static func formatCommandLine(command: String, args: [String]) -> String {
        ShellCommandTokenizer.formatCommandLine(command: command, args: args)
    }

    /// Formats `args` into a shell-quoted string that round-trips through `tokenizeCommandLine`.
    static func formatArguments(_ args: [String]) -> String {
        ShellCommandTokenizer.formatArguments(args)
    }
}
