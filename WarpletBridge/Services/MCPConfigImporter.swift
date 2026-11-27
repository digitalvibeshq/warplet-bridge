import Foundation

/// Scans known macOS MCP client config files (Claude Desktop, Cursor, VS Code, Claude Code,
/// Gemini / Antigravity, Codex) and parses their stdio servers using `MCPServerInputParser`.
struct MCPConfigImporter: Sendable {
    func configFileURLs(for source: MCPConfigSource) -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch source {
        case .claudeDesktop:
            return [home.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")]
        case .cursor:
            return [home.appendingPathComponent(".cursor/mcp.json")]
        case .vsCode:
            return [home.appendingPathComponent("Library/Application Support/Code/User/mcp.json")]
        case .claudeCode:
            return [home.appendingPathComponent(".claude.json")]
        case .gemini:
            // Gemini CLI uses `settings.json`; Antigravity variants each keep an `mcp_config.json` one level down.
            let geminiDir = home.appendingPathComponent(".gemini")
            return [geminiDir.appendingPathComponent("settings.json")]
                + filesNamed("mcp_config.json", in: geminiDir, maxDepth: 1)
        case .codex:
            return [home.appendingPathComponent(".codex/config.toml")]
        }
    }

    /// Reads all known client config files on disk and returns discovered stdio MCP servers.
    func discoverAll() async -> [DiscoveredMCPServer] {
        await Task.detached(priority: .userInitiated) {
            var discovered: [DiscoveredMCPServer] = []
            for source in MCPConfigSource.allCases {
                var seenFiles: Set<String> = []
                var seenServers: Set<String> = []
                for url in configFileURLs(for: source) {
                    // Antigravity dirs symlink to the same file; read each real file once.
                    guard seenFiles.insert(url.resolvingSymlinksInPath().path).inserted,
                          let data = try? Data(contentsOf: url) else {
                        continue
                    }
                    let parsed = url.pathExtension == "toml"
                        ? MCPServerInputParser.parseCodexTOMLData(data)
                        : MCPServerInputParser.parseJSONConfigData(data)
                    let displayPath = (url.path as NSString).abbreviatingWithTildeInPath
                    for server in parsed where seenServers.insert(server.slug + "\0" + server.commandLineDisplay).inserted {
                        discovered.append(
                            DiscoveredMCPServer(
                                source: source,
                                configPath: displayPath,
                                server: server
                            )
                        )
                    }
                }
            }
            return discovered
        }.value
    }

    private func filesNamed(_ name: String, in directory: URL, maxDepth: Int) -> [URL] {
        guard maxDepth >= 0,
              let entries = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.isDirectoryKey],
                  options: [.skipsHiddenFiles]
              ) else {
            return []
        }
        var matches: [URL] = []
        for entry in entries.sorted(by: { $0.path < $1.path }) {
            if entry.lastPathComponent == name {
                matches.append(entry)
            } else if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                matches += filesNamed(name, in: entry, maxDepth: maxDepth - 1)
            }
        }
        return matches
    }
}
