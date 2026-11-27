import Testing
@testable import WarpletBridge

@Suite("ShellCommandTokenizer")
struct ShellCommandTokenizerTests {
    @Test("Tokenizes single quotes, double quotes, and escaped spaces")
    func tokenizeQuotedAndEscaped() {
        let input = #"npx -y "@modelcontextprotocol/server-filesystem" '/Users/my user/docs' foo\ bar"#
        let tokens = ShellCommandTokenizer.tokenize(input)
        #expect(tokens == [
            "npx",
            "-y",
            "@modelcontextprotocol/server-filesystem",
            "/Users/my user/docs",
            "foo bar",
        ])
    }

    @Test("Formats command line with quoting only when needed")
    func formatCommandLineRoundTrips() {
        let formatted = ShellCommandTokenizer.formatCommandLine(
            command: "npx",
            args: ["-y", "@playwright/mcp", "/path/with spaces/dir"]
        )
        #expect(formatted == #"npx -y @playwright/mcp "/path/with spaces/dir""#)
        #expect(ShellCommandTokenizer.tokenize(formatted) == [
            "npx", "-y", "@playwright/mcp", "/path/with spaces/dir",
        ])
    }

    @Test("Extracts target package or script past runner flags and subcommands")
    func extractTargetPackage() {
        #expect(
            ShellCommandTokenizer.extractTargetPackageOrScript(
                from: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
            ) == "@modelcontextprotocol/server-filesystem"
        )
        #expect(
            ShellCommandTokenizer.extractTargetPackageOrScript(
                from: ["--from", "mcp-server-git", "mcp-server-git"]
            ) == "mcp-server-git"
        )
        #expect(
            ShellCommandTokenizer.extractTargetPackageOrScript(
                from: ["run", "--directory", "/tmp/app", "server.py"]
            ) == "server.py"
        )
    }

    @Test("Derives clean human-readable names for scoped npm and python MCP packages")
    func deriveCleanNames() {
        #expect(
            ShellCommandTokenizer.deriveName(
                command: "npx",
                args: ["-y", "@playwright/mcp@latest"]
            ) == "Playwright"
        )
        #expect(
            ShellCommandTokenizer.deriveName(
                command: "npx",
                args: ["-y", "@modelcontextprotocol/server-filesystem", "/tmp"]
            ) == "Filesystem"
        )
        #expect(
            ShellCommandTokenizer.deriveName(
                command: "uvx",
                args: ["mcp-server-fetch"]
            ) == "Fetch"
        )
        #expect(
            ShellCommandTokenizer.humanizeName(from: "linear-mcp-server") == "Linear"
        )
        #expect(
            ShellCommandTokenizer.humanizeName(from: "github_mcp") == "GitHub"
        )
    }
}
