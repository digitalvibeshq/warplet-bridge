import Foundation

/// A single parameter extracted from an MCP tool's JSON Schema `inputSchema`.
struct MCPToolSchemaProperty: Identifiable, Hashable, Sendable {
    enum ValueKind: String, Hashable, Sendable {
        case string
        case integer
        case number
        case boolean
        case array
        case object
        case unknown
    }

    var id: String { name }
    let name: String
    let type: ValueKind
    let rawType: String
    let description: String?
    let isRequired: Bool
    let enumValues: [String]?
    let defaultValue: String?
}

/// Metadata for a single tool exposed by an MCP server (`tools/list`).
struct MCPToolInfo: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let description: String?
    let properties: [MCPToolSchemaProperty]
    let rawSchemaJSON: String
}

/// Metadata for a single resource exposed by an MCP server (`resources/list`).
struct MCPResourceInfo: Identifiable, Hashable, Sendable {
    var id: String { uri }
    let uri: String
    let name: String
    let description: String?
    let mimeType: String?
}

/// Metadata for a single prompt exposed by an MCP server (`prompts/list`).
struct MCPPromptInfo: Identifiable, Hashable, Sendable {
    struct Argument: Identifiable, Hashable, Sendable {
        var id: String { name }
        let name: String
        let description: String?
        let isRequired: Bool
    }

    var id: String { name }
    let name: String
    let description: String?
    let arguments: [Argument]
}

/// Snapshot of introspected capabilities for a running MCP server.
struct MCPServerCapabilitiesSnapshot: Equatable, Sendable {
    let serverName: String?
    let serverVersion: String?
    let tools: [MCPToolInfo]
    let resources: [MCPResourceInfo]
    let prompts: [MCPPromptInfo]
    let inspectedAt: Date
    let errorMessage: String?
}

/// Result returned when invoking a tool from the built-in MCP playground.
struct MCPToolCallResult: Equatable, Sendable {
    let isError: Bool
    let textContent: String
    let rawJSON: String
    let durationMs: Int
    let executedAt: Date
}

/// An external MCP client session tracked via `initialize` (`clientInfo`) and `Mcp-Session-Id`.
struct MCPClientSession: Identifiable, Equatable, Sendable {
    let id: String
    let clientName: String
    let clientVersion: String?
    let connectedAt: Date
    var lastActivityAt: Date
}

/// A single JSON-RPC call captured by the bridge proxy for the live traffic inspector.
struct MCPTrafficEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let serverID: UUID
    let timestamp: Date
    let sessionID: String
    let clientName: String
    let method: String
    let toolName: String?
    let argumentsSummary: String?
    let requestJSON: String
    let responseJSON: String?
    let statusCode: Int
    let durationMs: Int
    let isError: Bool
    let errorMessage: String?

    var approximateByteCount: Int {
        requestJSON.utf8.count + (responseJSON?.utf8.count ?? 0) + 256
    }

    init(
        id: UUID = UUID(),
        serverID: UUID,
        timestamp: Date = Date(),
        sessionID: String,
        clientName: String,
        method: String,
        toolName: String? = nil,
        argumentsSummary: String? = nil,
        requestJSON: String,
        responseJSON: String? = nil,
        statusCode: Int = 200,
        durationMs: Int,
        isError: Bool = false,
        errorMessage: String? = nil
    ) {
        self.id = id
        self.serverID = serverID
        self.timestamp = timestamp
        self.sessionID = sessionID
        self.clientName = clientName
        self.method = method
        self.toolName = toolName
        self.argumentsSummary = argumentsSummary
        self.requestJSON = requestJSON
        self.responseJSON = responseJSON
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.isError = isError
        self.errorMessage = errorMessage
    }
}
