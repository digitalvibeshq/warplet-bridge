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
    /// Full stdio command passed to `supergateway --stdio`, e.g. `npx -y foobar` or `/usr/bin/safaridriver --mcp`.
    var command: String
    /// Additional environment variables injected into the launched process.
    var environment: [String: String] = [:]
    /// Optional working directory for the launched process.
    var workingDirectory: String? = nil
    /// Whether this server starts automatically when Warplet Bridge launches.
    var autoStart: Bool = false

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
