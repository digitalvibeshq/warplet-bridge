import Foundation

/// Persisted configuration for a single local stdio MCP server exposed by Warplet Bridge.
struct MCPServerConfig: Identifiable, Codable, Hashable, Sendable {
    /// URL-safe identifier used in the bridge HTTP route (`/mcp/<id>`).
    var id: String
    /// Human-readable name displayed in the sidebar and `/servers` manifest.
    var name: String
    /// Full stdio command passed to `supergateway --stdio`, e.g. `npx -y foobar` or `/usr/bin/safaridriver --mcp`.
    var command: String
    /// Additional environment variables injected into the launched process.
    var environment: [String: String]
    /// Optional working directory for the launched process.
    var workingDirectory: String?
    /// Whether this server starts automatically when Warplet Bridge launches.
    var autoStart: Bool

    init(
        id: String,
        name: String,
        command: String,
        environment: [String: String] = [:],
        workingDirectory: String? = nil,
        autoStart: Bool = false
    ) {
        self.id = id
        self.name = name
        self.command = command
        self.environment = environment
        self.workingDirectory = workingDirectory
        self.autoStart = autoStart
    }

    /// Relative path where this server is exposed on the local bridge HTTP server.
    var endpointPath: String {
        "/mcp/\(id)"
    }

    /// Full localhost URL for this server given the bridge listening port.
    func endpointURL(port: Int) -> String {
        "http://127.0.0.1:\(port)\(endpointPath)"
    }

    /// Generates a lowercase URL-safe slug suitable for `/mcp/<id>`.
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

    /// Validates whether a string is a safe route slug (`[a-z0-9][a-z0-9-_]*`).
    static func isValidSlug(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        guard let first = value.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else {
            return false
        }
        return value.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}
