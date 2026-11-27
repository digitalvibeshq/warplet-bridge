import Foundation

/// Shared localhost address helpers for Warplet Bridge HTTP endpoints.
enum BridgeURL {
    static let host = "127.0.0.1"
    static let defaultPort = 41937

    static func base(port: Int) -> String {
        "http://\(host):\(port)"
    }

    static func servers(port: Int) -> String {
        "\(base(port: port))/servers"
    }

    static func endpoint(slug: String, port: Int) -> String {
        "\(base(port: port))/mcp/\(slug)"
    }
}

/// Persisted configuration for a single local stdio MCP server exposed by Warplet Bridge.
struct MCPServerConfig: Identifiable, Codable, Hashable, Sendable {
    /// Immutable server identifier.
    let id: UUID
    /// Editable URL-safe slug used in the bridge HTTP route (`/mcp/<slug>`).
    var slug: String
    /// Human-readable name displayed in the sidebar and `/servers` manifest.
    var name: String
    /// Executable name or path launched by the bridge, e.g. `npx` or `/usr/bin/safaridriver`.
    var command: String
    /// Arguments passed directly to `command` without shell re-parsing.
    var args: [String] = []
    /// Additional environment variables injected into the launched process.
    var environment: [String: String] = [:]
    /// Optional working directory for the launched process.
    var workingDirectory: String? = nil
    /// Whether this server starts automatically when Warplet Bridge launches.
    var autoStart: Bool = true

    init(
        id: UUID = UUID(),
        slug: String,
        name: String,
        command: String,
        args: [String] = [],
        environment: [String: String] = [:],
        workingDirectory: String? = nil,
        autoStart: Bool = true
    ) {
        self.id = id
        self.slug = slug
        self.name = name
        self.command = command
        self.args = args
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.autoStart = autoStart
    }

    private enum CodingKeys: String, CodingKey {
        case id, slug, name, command, args, environment, workingDirectory, autoStart
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.slug = try container.decode(String.self, forKey: .slug)
        self.name = try container.decode(String.self, forKey: .name)
        let rawCommand = try container.decode(String.self, forKey: .command)
        let decodedArgs = try container.decodeIfPresent([String].self, forKey: .args)
        self.environment = try container.decodeIfPresent([String: String].self, forKey: .environment) ?? [:]
        self.workingDirectory = try container.decodeIfPresent(String.self, forKey: .workingDirectory)
        self.autoStart = try container.decodeIfPresent(Bool.self, forKey: .autoStart) ?? true

        if let decodedArgs {
            self.command = rawCommand
            self.args = decodedArgs
        } else {
            // Migrate legacy single-string shell commands into command + args.
            let tokens = MCPServerInputParser.tokenizeCommandLine(rawCommand)
            if let first = tokens.first {
                self.command = first
                self.args = Array(tokens.dropFirst())
            } else {
                self.command = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                self.args = []
            }
        }
    }

    /// Shell-quoted command line representation for display and editing.
    var commandLineDisplay: String {
        MCPServerInputParser.formatCommandLine(command: command, args: args)
    }

    /// Relative path where this server is exposed on the local bridge HTTP server.
    var endpointPath: String {
        "/mcp/\(slug)"
    }

    /// Full localhost URL for this server given the bridge listening port.
    func endpointURL(port: Int) -> String {
        BridgeURL.endpoint(slug: slug, port: port)
    }

    /// Generates a lowercase URL-safe slug suitable for `/mcp/<slug>`.
    static func makeSlug(from input: String) -> String {
        let lowercased = input.lowercased()
        var result = ""
        var lastWasHyphen = false

        for scalar in lowercased.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                result.unicodeScalars.append(scalar)
                lastWasHyphen = false
            } else if !lastWasHyphen, !result.isEmpty {
                result.append("-")
                lastWasHyphen = true
            }
        }

        while result.last == "-" {
            result.removeLast()
        }

        return result
    }
}
