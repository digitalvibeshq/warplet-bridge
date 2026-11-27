import SwiftUI

/// Supported client configuration snippet formats for the "Connect..." popover.
enum ClientConfigFormat: String, CaseIterable, Identifiable {
    case claudeCode
    case cursor
    case vsCode
    case codex
    case curl

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .cursor: "Cursor"
        case .vsCode: "VS Code"
        case .codex: "Codex"
        case .curl: "cURL"
        }
    }

    var instructionText: String {
        switch self {
        case .claudeCode:
            return "Run in Terminal to register this server in Claude Code."
        case .cursor:
            return "Add under mcpServers in ~/.cursor/mcp.json."
        case .vsCode:
            return "Add under servers in .vscode/mcp.json or your VS Code user mcp.json."
        case .codex:
            return "Add to ~/.codex/config.toml."
        case .curl:
            return "Test the Streamable HTTP endpoint directly from Terminal."
        }
    }

    func snippet(server: MCPServerConfig, url: String, bearerToken: String) -> String {
        let safeSlug = server.slug.replacingOccurrences(of: "\"", with: "")
        switch self {
        case .claudeCode:
            return """
            claude mcp add --transport http \(safeSlug) \(url) \\
              --header "Authorization: Bearer \(bearerToken)"
            """
        case .cursor:
            return """
            {
              "mcpServers": {
                "\(safeSlug)": {
                  "url": "\(url)",
                  "headers": {
                    "Authorization": "Bearer \(bearerToken)"
                  }
                }
              }
            }
            """
        case .vsCode:
            return """
            {
              "servers": {
                "\(safeSlug)": {
                  "type": "http",
                  "url": "\(url)",
                  "headers": {
                    "Authorization": "Bearer \(bearerToken)"
                  }
                }
              }
            }
            """
        case .codex:
            return """
            [mcp_servers.\(safeSlug)]
            url = "\(url)"
            http_headers = { Authorization = "Bearer \(bearerToken)" }
            """
        case .curl:
            return """
            curl -sS -X POST "\(url)" \\
              -H "Authorization: Bearer \(bearerToken)" \\
              -H "Content-Type: application/json" \\
              -H "Accept: application/json, text/event-stream" \\
              -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"curl","version":"1.0"}}}'
            """
        }
    }
}

/// Popover/sheet producing ready-to-paste HTTP MCP client configurations with URL and bearer token filled in.
struct ClientConnectSheetView: View {
    let server: MCPServerConfig
    let url: String
    let bearerToken: String

    @State private var selectedFormat: ClientConfigFormat = .claudeCode

    var body: some View {
        let snippet = selectedFormat.snippet(server: server, url: url, bearerToken: bearerToken)

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connect a Client")
                        .font(.headline)
                    Text("Use \(server.name) over local Streamable HTTP from any MCP client.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Picker("Client", selection: $selectedFormat) {
                ForEach(ClientConfigFormat.allCases) { format in
                    Text(format.displayLabel).tag(format)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(selectedFormat.instructionText)
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView([.vertical, .horizontal]) {
                Text(snippet)
                    .font(.caption.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(height: 150)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
            )

            HStack {
                Text("Includes your local bearer token.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                CopyActionButton(
                    title: "Copy Snippet",
                    prominent: true,
                    valueProvider: { snippet }
                )
            }
        }
        .padding(16)
        .frame(width: 470)
    }
}
