import Foundation

/// Pure Foundation parsers for MCP introspection payloads (`tools/list`, `resources/list`,
/// `prompts/list`, `tools/call`), `clientInfo`, and byte-bounded `MCPTrafficEvent` construction.
enum MCPTrafficAndSchemaParser {
    /// Maximum UTF-8 byte budget stored per request or response payload in a traffic event.
    static let maxPayloadBytes = 32 * 1024

    struct RequestMetadata: Sendable {
        let method: String
        let toolName: String?
        let argumentsSummary: String?
        let requestJSON: String
    }

    // MARK: - Client & Server Info

    static func extractClientInfo(from initializeMessage: [String: Any]) -> (name: String?, version: String?) {
        guard let params = initializeMessage["params"] as? [String: Any],
              let clientInfo = params["clientInfo"] as? [String: Any] else {
            return (nil, nil)
        }
        let rawName = (clientInfo["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVersion = (clientInfo["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            name: (rawName?.isEmpty == false) ? rawName : nil,
            version: (rawVersion?.isEmpty == false) ? rawVersion : nil
        )
    }

    static func extractServerInfo(from initializeResult: [String: Any]) -> (name: String?, version: String?) {
        guard let serverInfo = initializeResult["serverInfo"] as? [String: Any] else {
            return (nil, nil)
        }
        let name = (serverInfo["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let version = (serverInfo["version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (
            name: (name?.isEmpty == false) ? name : nil,
            version: (version?.isEmpty == false) ? version : nil
        )
    }

    // MARK: - Traffic Event Construction (Bounded Bytes, Single Parse)

    static func extractRequestMetadata(from requestObject: [String: Any]) -> RequestMetadata {
        let method = requestObject["method"] as? String ?? "unknown"
        let params = requestObject["params"] as? [String: Any]

        let toolName: String?
        let argumentsSummary: String?
        if method == "tools/call", let params {
            toolName = params["name"] as? String
            if let args = params["arguments"] as? [String: Any], !args.isEmpty {
                argumentsSummary = summarizeArguments(args)
            } else {
                argumentsSummary = nil
            }
        } else if method == "resources/read", let uri = params?["uri"] as? String {
            toolName = nil
            argumentsSummary = uri
        } else if method == "prompts/get", let name = params?["name"] as? String {
            toolName = name
            argumentsSummary = nil
        } else {
            toolName = nil
            argumentsSummary = nil
        }

        return RequestMetadata(
            method: method,
            toolName: toolName,
            argumentsSummary: argumentsSummary,
            requestJSON: boundedPrettyJSONString(from: requestObject)
        )
    }

    static func makeTrafficEvent(
        serverID: UUID,
        sessionID: String,
        clientName: String,
        metadata: RequestMetadata,
        responseData: Data?,
        rpcErrorMessage: String?,
        toolReturnedError: Bool,
        statusCode: Int,
        durationMs: Int,
        forcedErrorMessage: String? = nil
    ) -> MCPTrafficEvent {
        let responseJSON = responseData.map { boundedJSONString(from: $0) }

        var isError = forcedErrorMessage != nil
        var errorMessage = forcedErrorMessage
        if let rpcErrorMessage {
            isError = true
            errorMessage = rpcErrorMessage
        } else if toolReturnedError {
            isError = true
            errorMessage = "Tool returned an error"
        }

        return MCPTrafficEvent(
            serverID: serverID,
            sessionID: sessionID,
            clientName: clientName,
            method: metadata.method,
            toolName: metadata.toolName,
            argumentsSummary: metadata.argumentsSummary,
            requestJSON: metadata.requestJSON,
            responseJSON: responseJSON,
            statusCode: isError && statusCode == 200 ? 500 : statusCode,
            durationMs: durationMs,
            isError: isError,
            errorMessage: errorMessage
        )
    }

    static func summarizeArguments(_ args: [String: Any]) -> String {
        let keys = args.keys.sorted()
        var parts: [String] = []
        for key in keys.prefix(3) {
            let raw = args[key]
            let rendered: String
            if let str = raw as? String {
                let clipped = str.count > 36 ? String(str.prefix(36)) + "..." : str
                rendered = "\"\(clipped)\""
            } else if let num = raw as? NSNumber {
                if CFGetTypeID(num) == CFBooleanGetTypeID() {
                    rendered = num.boolValue ? "true" : "false"
                } else {
                    rendered = num.stringValue
                }
            } else if let arr = raw as? [Any] {
                rendered = "[\(arr.count)]"
            } else if raw is [String: Any] {
                rendered = "{...}"
            } else {
                rendered = "null"
            }
            parts.append("\(key): \(rendered)")
        }
        if keys.count > 3 {
            parts.append("+\(keys.count - 3) more")
        }
        return "{\(parts.joined(separator: ", "))}"
    }

    // MARK: - Bounded Payload Formatting

    static func boundedPrettyJSONString(from object: Any, maxBytes: Int = maxPayloadBytes) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
              ) else {
            return "{}"
        }
        return truncateUTF8(data, maxBytes: maxBytes)
    }

    /// Formats a raw JSON wire payload with byte capping. Large payloads (> maxBytes) are truncated
    /// directly without re-parsing so multi-MB responses never stall the UI.
    static func boundedJSONString(from data: Data, maxBytes: Int = maxPayloadBytes) -> String {
        if data.count > maxBytes {
            return truncateUTF8(data, maxBytes: maxBytes)
        }
        if let obj = try? JSONSerialization.jsonObject(with: data),
           JSONSerialization.isValidJSONObject(obj),
           let pretty = try? JSONSerialization.data(
               withJSONObject: obj,
               options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
           ) {
            return truncateUTF8(pretty, maxBytes: maxBytes)
        }
        return truncateUTF8(data, maxBytes: maxBytes)
    }

    static func truncateUTF8(_ data: Data, maxBytes: Int = maxPayloadBytes) -> String {
        guard data.count > maxBytes else {
            return String(decoding: data, as: UTF8.self)
        }
        let prefixSlice = data.prefix(maxBytes)
        let prefixText = String(decoding: prefixSlice, as: UTF8.self)
        let totalKB = max(1, (data.count + 512) / 1024)
        return "\(prefixText)\n... (truncated, \(totalKB) KB total)"
    }

    // MARK: - MCP Capabilities & Tool Call Parsing

    static func extractJSONRPCErrorMessage(from response: [String: Any]) -> String? {
        guard let error = response["error"] as? [String: Any] else {
            return nil
        }
        let message = (error["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let message, !message.isEmpty {
            return message
        }
        if let code = error["code"] as? Int {
            return "JSON-RPC error \(code)"
        }
        return "JSON-RPC error"
    }

    /// Returns `true` if `response` contains a JSON-RPC `-32601` ("Method not found") error,
    /// indicating the MCP server simply does not implement an optional capability (such as resources or prompts).
    static func isMethodNotFoundError(in response: [String: Any]) -> Bool {
        guard let error = response["error"] as? [String: Any] else {
            return false
        }
        if let code = (error["code"] as? NSNumber)?.intValue, code == -32601 {
            return true
        }
        if let message = error["message"] as? String,
           message.localizedCaseInsensitiveContains("method not found") {
            return true
        }
        return false
    }

    static func parseToolInfo(from raw: [String: Any]) -> MCPToolInfo? {
        guard let name = raw["name"] as? String, !name.isEmpty else { return nil }
        let description = (raw["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let schema = raw["inputSchema"] as? [String: Any] ?? [:]
        let properties = parseToolProperties(from: schema)
        let rawSchemaJSON = boundedPrettyJSONString(from: schema)
        return MCPToolInfo(
            name: name,
            description: (description?.isEmpty == false) ? description : nil,
            properties: properties,
            rawSchemaJSON: rawSchemaJSON
        )
    }

    static func parseToolProperties(from schema: [String: Any]) -> [MCPToolSchemaProperty] {
        guard let rawProps = schema["properties"] as? [String: Any] else { return [] }
        let requiredSet = Set((schema["required"] as? [String]) ?? [])

        return rawProps.compactMap { key, value -> MCPToolSchemaProperty? in
            guard let propDict = value as? [String: Any] else { return nil }
            let rawType: String
            if let typeStr = propDict["type"] as? String {
                rawType = typeStr
            } else if let typeArr = propDict["type"] as? [String] {
                rawType = typeArr.filter { $0 != "null" }.first ?? typeArr.first ?? "any"
            } else {
                rawType = "any"
            }

            let kind = MCPToolSchemaProperty.ValueKind(rawValue: rawType.lowercased()) ?? .unknown
            let desc = (propDict["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let enumValues = (propDict["enum"] as? [Any])?.compactMap(stringifySchemaScalar)
            let defaultValue = propDict["default"].flatMap(stringifySchemaScalar)

            return MCPToolSchemaProperty(
                name: key,
                type: kind,
                rawType: rawType,
                description: (desc?.isEmpty == false) ? desc : nil,
                isRequired: requiredSet.contains(key),
                enumValues: (enumValues?.isEmpty == false) ? enumValues : nil,
                defaultValue: defaultValue
            )
        }.sorted { lhs, rhs in
            if lhs.isRequired != rhs.isRequired {
                return lhs.isRequired
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    static func parseResourceInfo(from raw: [String: Any]) -> MCPResourceInfo? {
        guard let uri = raw["uri"] as? String, !uri.isEmpty else { return nil }
        let name = (raw["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = (raw["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let mime = (raw["mimeType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return MCPResourceInfo(
            uri: uri,
            name: (name?.isEmpty == false) ? name! : uri,
            description: (desc?.isEmpty == false) ? desc : nil,
            mimeType: (mime?.isEmpty == false) ? mime : nil
        )
    }

    static func parsePromptInfo(from raw: [String: Any]) -> MCPPromptInfo? {
        guard let name = raw["name"] as? String, !name.isEmpty else { return nil }
        let desc = (raw["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawArgs = (raw["arguments"] as? [[String: Any]]) ?? []
        let args = rawArgs.compactMap { item -> MCPPromptInfo.Argument? in
            guard let argName = item["name"] as? String, !argName.isEmpty else { return nil }
            let argDesc = (item["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let isRequired = (item["required"] as? Bool) ?? false
            return MCPPromptInfo.Argument(
                name: argName,
                description: (argDesc?.isEmpty == false) ? argDesc : nil,
                isRequired: isRequired
            )
        }
        return MCPPromptInfo(
            name: name,
            description: (desc?.isEmpty == false) ? desc : nil,
            arguments: args
        )
    }

    static func parseToolCallResult(
        from responseData: Data,
        durationMs: Int
    ) -> MCPToolCallResult {
        let rawJSON = boundedJSONString(from: responseData)
        guard let parsed = try? JSONSerialization.jsonObject(with: responseData) as? [String: Any] else {
            return MCPToolCallResult(
                isError: true,
                textContent: "Server returned an unreadable response.",
                rawJSON: rawJSON,
                durationMs: durationMs,
                executedAt: Date()
            )
        }

        if let rpcError = extractJSONRPCErrorMessage(from: parsed) {
            return MCPToolCallResult(
                isError: true,
                textContent: rpcError,
                rawJSON: rawJSON,
                durationMs: durationMs,
                executedAt: Date()
            )
        }

        let resultObj = parsed["result"] as? [String: Any] ?? [:]
        let isError = (resultObj["isError"] as? Bool) ?? false
        let text = extractToolCallText(from: resultObj)

        return MCPToolCallResult(
            isError: isError,
            textContent: text.isEmpty ? rawJSON : text,
            rawJSON: rawJSON,
            durationMs: durationMs,
            executedAt: Date()
        )
    }

    static func extractToolCallText(from result: [String: Any]) -> String {
        guard let content = result["content"] as? [[String: Any]] else {
            return ""
        }
        var blocks: [String] = []
        for item in content {
            let type = item["type"] as? String ?? "text"
            if type == "text", let text = item["text"] as? String {
                blocks.append(text)
            } else if type == "image" {
                let mime = item["mimeType"] as? String ?? "image/*"
                blocks.append("[Image: \(mime)]")
            } else if type == "resource", let resource = item["resource"] as? [String: Any] {
                if let text = resource["text"] as? String {
                    blocks.append(text)
                } else if let uri = resource["uri"] as? String {
                    blocks.append("[Resource: \(uri)]")
                }
            } else if let data = try? JSONSerialization.data(
                withJSONObject: item,
                options: [.prettyPrinted, .sortedKeys]
            ), let text = String(data: data, encoding: .utf8) {
                blocks.append(text)
            }
        }
        return blocks.joined(separator: "\n\n")
    }

    private static func stringifySchemaScalar(_ value: Any) -> String? {
        if let str = value as? String { return str }
        if let num = value as? NSNumber {
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue ? "true" : "false"
            }
            return num.stringValue
        }
        return nil
    }
}
