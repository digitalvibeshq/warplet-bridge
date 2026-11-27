import Foundation
import Testing

@Suite("MCPTrafficAndSchemaParser")
struct MCPTrafficAndSchemaParserTests {
    @Test("Parses tool schema with required flags, enums, and defaults")
    func parseToolSchema() throws {
        let rawTool: [String: Any] = [
            "name": "search_issues",
            "description": "Search issues in Linear",
            "inputSchema": [
                "type": "object",
                "required": ["query"],
                "properties": [
                    "query": [
                        "type": "string",
                        "description": "Search query",
                    ],
                    "state": [
                        "type": "string",
                        "enum": ["open", "closed"],
                        "default": "open",
                    ],
                    "limit": [
                        "type": "integer",
                        "default": 20,
                    ],
                ],
            ],
        ]

        let tool = try #require(MCPTrafficAndSchemaParser.parseToolInfo(from: rawTool))
        #expect(tool.name == "search_issues")
        #expect(tool.description == "Search issues in Linear")
        #expect(tool.properties.count == 3)

        // Required properties sort ahead of optional ones.
        #expect(tool.properties.first?.name == "query")
        #expect(tool.properties.first?.isRequired == true)

        let stateProp = try #require(tool.properties.first(where: { $0.name == "state" }))
        #expect(stateProp.enumValues == ["open", "closed"])
        #expect(stateProp.defaultValue == "open")
        #expect(stateProp.isRequired == false)
    }

    @Test("Truncates oversized payloads cleanly at UTF-8 character boundaries")
    func boundedPayloadTruncation() {
        // Build a > 32 KB string containing 4-byte emoji characters so naive byte slicing would split codepoints.
        let repeatedEmoji = String(repeating: "🚀", count: 12_000) // 48,000 UTF-8 bytes
        let data = Data(repeatedEmoji.utf8)

        let bounded = MCPTrafficAndSchemaParser.boundedJSONString(from: data, maxBytes: 1024)
        #expect(bounded.contains("truncated"))
        #expect(bounded.utf8.count < 1200)
        // Must be valid UTF-8 with zero replacement characters (U+FFFD).
        #expect(!bounded.contains("\u{FFFD}"))
    }

    @Test("Summarizes tool call arguments with key cap and boolean/number fidelity")
    func summarizeArguments() {
        let summary = MCPTrafficAndSchemaParser.summarizeArguments([
            "a": "hello",
            "b": true,
            "c": 42,
            "d": ["x", "y"],
        ])
        #expect(summary.contains(#"a: "hello""#))
        #expect(summary.contains("b: true"))
        #expect(summary.contains("c: 42"))
        #expect(summary.contains("+1 more"))
    }

    @Test("Extracts clientInfo from initialize params")
    func extractClientInfo() {
        let message: [String: Any] = [
            "method": "initialize",
            "params": [
                "clientInfo": [
                    "name": "Warplet",
                    "version": "1.2.3",
                ],
            ],
        ]
        let info = MCPTrafficAndSchemaParser.extractClientInfo(from: message)
        #expect(info.name == "Warplet")
        #expect(info.version == "1.2.3")
    }

    @Test("Identifies JSON-RPC -32601 Method not found errors cleanly")
    func detectsMethodNotFound() {
        #expect(
            MCPTrafficAndSchemaParser.isMethodNotFoundError(in: [
                "error": ["code": -32601, "message": "Method not found"],
            ]) == true
        )
        #expect(
            MCPTrafficAndSchemaParser.isMethodNotFoundError(in: [
                "error": ["code": -32000, "message": "resources/list: method not found"],
            ]) == true
        )
        #expect(
            MCPTrafficAndSchemaParser.isMethodNotFoundError(in: [
                "error": ["code": -32602, "message": "Invalid params"],
            ]) == false
        )
        #expect(
            MCPTrafficAndSchemaParser.isMethodNotFoundError(in: [
                "result": ["tools": []],
            ]) == false
        )
    }
}
