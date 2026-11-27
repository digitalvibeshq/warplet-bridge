import Foundation
import Testing
@testable import WarpletBridge

@Suite("MCPConfigParsers")
struct MCPConfigParsersTests {
    @Test("Parses raw command line into a single server")
    func parseRawCommandLine() throws {
        let parsed = MCPServerInputParser.parse("npx -y @playwright/mcp@latest --headless")
        #expect(parsed.count == 1)
        let server = try #require(parsed.first)
        #expect(server.command == "npx")
        #expect(server.args == ["-y", "@playwright/mcp@latest", "--headless"])
        #expect(server.name == "Playwright")
    }

    @Test("Parses Claude Desktop / Cursor mcpServers JSON with env and cwd")
    func parseClaudeDesktopJSON() throws {
        let json = """
        {
          "mcpServers": {
            "linear-mcp-server": {
              "command": "npx",
              "args": ["-y", "@linear/mcp"],
              "env": { "LINEAR_API_KEY": "lin_api_test" },
              "cwd": "/tmp"
            },
            "remote-only": {
              "url": "https://example.com/mcp"
            }
          }
        }
        """
        let parsed = MCPServerInputParser.parse(json)
        #expect(parsed.count == 1)
        let server = try #require(parsed.first)
        #expect(server.slug == "linear-mcp-server")
        #expect(server.name == "Linear")
        #expect(server.command == "npx")
        #expect(server.args == ["-y", "@linear/mcp"])
        #expect(server.environment == ["LINEAR_API_KEY": "lin_api_test"])
        #expect(server.workingDirectory == "/tmp")
    }

    @Test("Parses VS Code servers JSON wrapper")
    func parseVSCodeServersJSON() {
        let json = """
        {
          "servers": {
            "fs": {
              "type": "stdio",
              "command": "npx",
              "args": ["-y", "@modelcontextprotocol/server-filesystem", "/Users/test"]
            }
          }
        }
        """
        let parsed = MCPServerInputParser.parse(json)
        #expect(parsed.count == 1)
        #expect(parsed[0].command == "npx")
        #expect(parsed[0].args == ["-y", "@modelcontextprotocol/server-filesystem", "/Users/test"])
    }

    @Test("Parses single server JSON object")
    func parseSingleServerJSON() {
        let json = """
        {
          "command": "uvx",
          "args": ["mcp-server-fetch"]
        }
        """
        let parsed = MCPServerInputParser.parse(json)
        #expect(parsed.count == 1)
        #expect(parsed[0].command == "uvx")
        #expect(parsed[0].args == ["mcp-server-fetch"])
        #expect(parsed[0].name == "Fetch")
    }

    @Test("Parses Codex TOML stdio servers with inline and subtable env while skipping HTTP URLs")
    func parseCodexTOML() throws {
        let toml = """
        model = "gpt-5"

        [mcp_servers.filesystem]
        command = "npx"
        args = ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
        env = { NODE_ENV = "production", DEBUG = "1" }

        [mcp_servers.github]
        command = "npx"
        args = ["-y", "@modelcontextprotocol/server-github"]

        [mcp_servers.github.env]
        GITHUB_TOKEN = "ghp_secret"

        [mcp_servers.remote_http]
        url = "https://mcp.example.com"
        """
        let parsed = MCPServerInputParser.parseCodexTOMLData(Data(toml.utf8))
        #expect(parsed.count == 2)

        let bySlug = Dictionary(uniqueKeysWithValues: parsed.map { ($0.slug, $0) })
        let fs = try #require(bySlug["filesystem"])
        #expect(fs.command == "npx")
        #expect(fs.args == ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"])
        #expect(fs.environment["NODE_ENV"] == "production")
        #expect(fs.environment["DEBUG"] == "1")

        let gh = try #require(bySlug["github"])
        #expect(gh.environment["GITHUB_TOKEN"] == "ghp_secret")
        #expect(bySlug["remote_http"] == nil)
    }
}
