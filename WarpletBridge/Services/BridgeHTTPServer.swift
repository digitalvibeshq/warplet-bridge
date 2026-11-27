import Foundation
import HTTPTypes
import Hummingbird
import NIOCore

/// Snapshot of bridge configuration and runtime state pulled per incoming HTTP request.
struct BridgeRoutingSnapshot: Sendable {
    struct Server: Sendable {
        let config: MCPServerConfig
        let status: ServerStatus
    }

    let port: Int
    let bearerToken: String
    let servers: [Server]
}

/// Localhost Hummingbird HTTP server (`127.0.0.1:<port>`) exposing `/servers` and Streamable HTTP `/mcp/<slug>`.
@MainActor
final class BridgeHTTPServer {
    private struct ServersResponse: Codable, Sendable {
        struct ServerDTO: Codable, Sendable {
            let id: String
            let name: String
            let status: String
            let endpoint: String
            let url: String
            let transport: String
        }

        let bridgeVersion: String
        let port: Int
        let servers: [ServerDTO]
    }

    private struct ErrorResponse: Codable, Sendable {
        let error: String
    }

    private struct JSONRPCErrorResponse: Encodable, Sendable {
        struct Body: Encodable, Sendable {
            let code: Int
            let message: String
        }

        let jsonrpc = "2.0"
        let error: Body
    }

    private struct RequestHandler: Sendable {
        private static let maxRequestBodyBytes = 16 * 1024 * 1024
        private static let sessionIDHeader = HTTPField.Name("Mcp-Session-Id")!

        let processManager: MCPProcessManager
        let snapshotProvider: @Sendable () async -> BridgeRoutingSnapshot

        func buildRouter() -> Router<BasicRequestContext> {
            let router = Router()

            router.get("/servers") { request, _ -> Response in
                let snapshot = await snapshotProvider()
                if let rejection = Self.validateSecurity(request: request, expectedToken: snapshot.bearerToken) {
                    return rejection
                }

                let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
                let dtos = snapshot.servers.map { entry in
                    ServersResponse.ServerDTO(
                        id: entry.config.slug,
                        name: entry.config.name,
                        status: entry.status.apiStatusString,
                        endpoint: entry.config.endpointPath,
                        url: entry.config.endpointURL(port: snapshot.port),
                        transport: "streamable-http"
                    )
                }
                let payload = ServersResponse(
                    bridgeVersion: version,
                    port: snapshot.port,
                    servers: dtos
                )
                return Self.jsonResponse(status: .ok, value: payload)
            }

            let methods: [HTTPRequest.Method] = [.post, .get, .delete, .options]
            for method in methods {
                router.on("/mcp/:slug", method: method) { request, context in
                    await handleMCP(request: request, context: context)
                }
            }

            return router
        }

        private func handleMCP(request: Request, context: BasicRequestContext) async -> Response {
            let snapshot = await snapshotProvider()
            if let rejection = Self.validateSecurity(request: request, expectedToken: snapshot.bearerToken) {
                return rejection
            }

            guard let slug = context.parameters.get("slug"), !slug.isEmpty else {
                return Self.jsonError(status: .notFound, message: "Missing server ID")
            }

            guard let server = snapshot.servers.first(where: { $0.config.slug == slug }) else {
                return Self.jsonError(status: .notFound, message: "Unknown MCP server '\(slug)'")
            }

            guard server.status.isRunning else {
                return Self.jsonError(status: .serviceUnavailable, message: "MCP server '\(slug)' is not running")
            }

            let sessionID = request.headers[Self.sessionIDHeader]

            switch request.method {
            case .options:
                var headers = HTTPFields()
                headers[.allow] = "GET, POST, DELETE, OPTIONS"
                return Response(status: .noContent, headers: headers)

            case .post:
                return await handlePost(request: request, serverID: server.config.id, sessionID: sessionID)

            case .get:
                return await handleGet(request: request, serverID: server.config.id, sessionID: sessionID)

            case .delete:
                return await handleDelete(serverID: server.config.id, sessionID: sessionID)

            default:
                var headers = HTTPFields()
                headers[.allow] = "GET, POST, DELETE, OPTIONS"
                return Response(status: .methodNotAllowed, headers: headers)
            }
        }

        private func handlePost(request: Request, serverID: UUID, sessionID: String?) async -> Response {
            let bodyBuffer: ByteBuffer
            do {
                bodyBuffer = try await request.body.collect(upTo: Self.maxRequestBodyBytes)
            } catch {
                return Self.jsonRPCError(status: .badRequest, code: -32700, message: "Failed to read request body: \(error.localizedDescription)")
            }

            let bodyData = Data(buffer: bodyBuffer)

            do {
                let result = try await processManager.handlePost(
                    serverID: serverID,
                    body: bodyData,
                    sessionID: sessionID
                )

                switch result {
                case .accepted(let activeSessionID):
                    var headers = HTTPFields()
                    headers[Self.sessionIDHeader] = activeSessionID
                    return Response(status: .accepted, headers: headers)

                case .responses(let activeSessionID, let payloads, let isBatch):
                    var headers = HTTPFields()
                    headers[Self.sessionIDHeader] = activeSessionID

                    let accept = request.headers[.accept]?.lowercased() ?? ""
                    if accept.contains("text/event-stream") {
                        headers[.contentType] = "text/event-stream"
                        headers[.cacheControl] = "no-cache"
                        var sseData = Data()
                        for payload in payloads {
                            sseData.append(Self.sseEvent(data: payload))
                        }
                        return Response(
                            status: .ok,
                            headers: headers,
                            body: .init(byteBuffer: ByteBuffer(bytes: sseData))
                        )
                    } else {
                        headers[.contentType] = "application/json; charset=utf-8"
                        let responseData: Data
                        if isBatch {
                            var combined = Data("[".utf8)
                            for (index, payload) in payloads.enumerated() {
                                if index > 0 { combined.append(0x2C) }
                                combined.append(payload)
                            }
                            combined.append(0x5D)
                            responseData = combined
                        } else {
                            responseData = payloads.first ?? Data("{}".utf8)
                        }
                        return Response(
                            status: .ok,
                            headers: headers,
                            body: .init(byteBuffer: ByteBuffer(bytes: responseData))
                        )
                    }
                }
            } catch let error as MCPBridgeError {
                return Self.response(for: error)
            } catch {
                return Self.jsonRPCError(status: .internalServerError, code: -32603, message: error.localizedDescription)
            }
        }

        private func handleGet(request: Request, serverID: UUID, sessionID: String?) async -> Response {
            if let accept = request.headers[.accept]?.lowercased(),
               !accept.contains("text/event-stream"),
               !accept.contains("*/*") {
                return Self.jsonError(status: .notAcceptable, message: "Client must accept text/event-stream")
            }

            do {
                let (activeSessionID, stream) = try await processManager.openEventStream(
                    serverID: serverID,
                    sessionID: sessionID
                )

                var headers = HTTPFields()
                headers[.contentType] = "text/event-stream"
                headers[.cacheControl] = "no-cache"
                headers[Self.sessionIDHeader] = activeSessionID

                let body = ResponseBody { writer in
                    for await messageData in stream {
                        let event = Self.sseEvent(data: messageData)
                        try await writer.write(ByteBuffer(bytes: event))
                    }
                    try await writer.finish(nil)
                }
                return Response(status: .ok, headers: headers, body: body)
            } catch let error as MCPBridgeError {
                return Self.response(for: error)
            } catch {
                return Self.jsonError(status: .internalServerError, message: error.localizedDescription)
            }
        }

        private func handleDelete(serverID: UUID, sessionID: String?) async -> Response {
            do {
                try await processManager.deleteSession(serverID: serverID, sessionID: sessionID)
                return Response(status: .noContent)
            } catch let error as MCPBridgeError {
                return Self.response(for: error)
            } catch {
                return Self.jsonError(status: .internalServerError, message: error.localizedDescription)
            }
        }

        // MARK: - Helpers

        private static func sseEvent(data: Data) -> Data {
            var frame = Data("event: message\ndata: ".utf8)
            frame.append(data)
            frame.append(Data("\n\n".utf8))
            return frame
        }

        private static func response(for error: MCPBridgeError) -> Response {
            switch error {
            case .serverNotRunning:
                jsonError(status: .serviceUnavailable, message: "MCP server is not running")
            case .invalidJSON(let detail):
                jsonRPCError(status: .badRequest, code: -32700, message: "Invalid JSON-RPC payload: \(detail)")
            case .missingSessionID:
                jsonRPCError(status: .badRequest, code: -32600, message: "Missing Mcp-Session-Id header")
            case .unknownSession:
                jsonRPCError(status: .notFound, code: -32001, message: "Session not found")
            case .processExited:
                jsonRPCError(status: .badGateway, code: -32603, message: "MCP server process exited")
            case .writeFailed(let detail):
                jsonRPCError(status: .badGateway, code: -32603, message: "Failed to write to MCP process: \(detail)")
            case .timeout:
                jsonRPCError(status: .gatewayTimeout, code: -32603, message: "MCP server request timed out")
            }
        }

        private static func validateSecurity(request: Request, expectedToken: String) -> Response? {
            if let host = request.head.authority, !isLoopbackHost(host) {
                return jsonError(status: .forbidden, message: "Forbidden host")
            }

            let authHeader = request.headers[.authorization]
            guard BridgeAuth.authorizationHeader(authHeader, matches: expectedToken) else {
                var response = jsonError(status: .unauthorized, message: "Unauthorized")
                response.headers[.wwwAuthenticate] = "Bearer"
                return response
            }

            return nil
        }

        private static func isLoopbackHost(_ rawHost: String) -> Bool {
            let trimmed = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let hostOnly: String
            if trimmed.hasPrefix("[") {
                if let endBracket = trimmed.firstIndex(of: "]") {
                    hostOnly = String(trimmed[...endBracket])
                } else {
                    hostOnly = trimmed
                }
            } else if let colon = trimmed.firstIndex(of: ":") {
                hostOnly = String(trimmed[..<colon])
            } else {
                hostOnly = trimmed
            }
            return hostOnly == BridgeURL.host || hostOnly == "localhost" || hostOnly == "[::1]"
        }

        private static func jsonResponse<T: Encodable>(status: HTTPResponse.Status, value: T) -> Response {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
            var headers = HTTPFields()
            headers[.contentType] = "application/json; charset=utf-8"
            return Response(status: status, headers: headers, body: .init(byteBuffer: ByteBuffer(bytes: data)))
        }

        private static func jsonError(status: HTTPResponse.Status, message: String) -> Response {
            jsonResponse(status: status, value: ErrorResponse(error: message))
        }

        private static func jsonRPCError(status: HTTPResponse.Status, code: Int, message: String) -> Response {
            jsonResponse(status: status, value: JSONRPCErrorResponse(error: .init(code: code, message: message)))
        }
    }

    private let processManager: MCPProcessManager
    private var serverTask: Task<Void, Never>?
    private var generation: UInt64 = 0

    var onStatusChange: ((BridgeServerStatus) -> Void)?

    init(processManager: MCPProcessManager) {
        self.processManager = processManager
    }

    func start(port: Int, snapshotProvider: @escaping @Sendable () async -> BridgeRoutingSnapshot) {
        serverTask?.cancel()
        serverTask = nil
        generation &+= 1
        let activeGeneration = generation

        onStatusChange?(.starting)

        let handler = RequestHandler(processManager: processManager, snapshotProvider: snapshotProvider)
        let router = handler.buildRouter()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname(BridgeURL.host, port: port)),
            onServerRunning: { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == activeGeneration else { return }
                    self.onStatusChange?(.listening(port: port))
                }
            }
        )

        serverTask = Task { [weak self] in
            do {
                try await app.runService()
                guard let self, self.generation == activeGeneration else { return }
                if !Task.isCancelled {
                    self.onStatusChange?(.stopped)
                }
            } catch is CancellationError {
                guard let self, self.generation == activeGeneration else { return }
                self.onStatusChange?(.stopped)
            } catch {
                guard let self, self.generation == activeGeneration else { return }
                self.onStatusChange?(.failed(error.localizedDescription))
            }
        }
    }

    func stop() {
        generation &+= 1
        serverTask?.cancel()
        serverTask = nil
        onStatusChange?(.stopped)
    }
}
