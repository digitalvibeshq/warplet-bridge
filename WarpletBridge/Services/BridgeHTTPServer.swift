import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOHTTP1

/// Snapshot of bridge configuration and runtime state consumed by incoming HTTP requests.
struct BridgeRoutingSnapshot: Sendable {
    struct ServerEntry: Codable, Sendable {
        let id: String
        let name: String
        let status: String
        let endpoint: String
        let url: String
        let transport: String
    }

    let port: Int
    let bearerToken: String
    let servers: [ServerEntry]
    /// Maps server ID to the localhost port where its `supergateway` process is listening.
    let runningPortsByID: [String: Int]
    /// All known server IDs (used to distinguish 404 vs 503).
    let configuredIDs: Set<String>
}

/// Localhost Hummingbird HTTP server (`127.0.0.1:<port>`) exposing `/servers` and `/mcp/<id>`.
final class BridgeHTTPServer: @unchecked Sendable {
    private struct ServersResponse: Codable, Sendable {
        let bridgeVersion: String
        let port: Int
        let servers: [BridgeRoutingSnapshot.ServerEntry]
    }

    private struct ErrorResponse: Codable, Sendable {
        let error: String
    }

    private let httpClient: HTTPClient
    private let snapshotProvider: @Sendable () async -> BridgeRoutingSnapshot
    private let onStatusChange: @Sendable (BridgeServerStatus) -> Void

    private var serverTask: Task<Void, Never>?

    init(
        snapshotProvider: @escaping @Sendable () async -> BridgeRoutingSnapshot,
        onStatusChange: @escaping @Sendable (BridgeServerStatus) -> Void
    ) {
        var config = HTTPClient.Configuration()
        config.timeout = .init(connect: .seconds(10), read: .seconds(300))
        config.redirectConfiguration = .disallow
        self.httpClient = HTTPClient(eventLoopGroupProvider: .singleton, configuration: config)
        self.snapshotProvider = snapshotProvider
        self.onStatusChange = onStatusChange
    }

    func start(port: Int) {
        stop()
        onStatusChange(.starting)

        let router = buildRouter()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname("127.0.0.1", port: port)),
            onServerRunning: { [onStatusChange] _ in
                onStatusChange(.listening(port: port))
            }
        )

        serverTask = Task { [onStatusChange] in
            do {
                try await app.runService()
                if !Task.isCancelled {
                    onStatusChange(.stopped)
                }
            } catch is CancellationError {
                onStatusChange(.stopped)
            } catch {
                onStatusChange(.failed(error.localizedDescription))
            }
        }
    }

    func stop() {
        serverTask?.cancel()
        serverTask = nil
    }

    func shutdownClient() {
        stop()
        try? httpClient.syncShutdown()
    }

    // MARK: - Router

    private func buildRouter() -> Router<BasicRequestContext> {
        let router = Router()

        router.get("/servers") { [weak self] request, _ -> Response in
            guard let self else {
                return Self.jsonError(status: .serviceUnavailable, message: "Bridge unavailable")
            }
            let snapshot = await self.snapshotProvider()
            if let rejection = Self.validateSecurity(request: request, expectedToken: snapshot.bearerToken) {
                return rejection
            }

            let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
            let payload = ServersResponse(
                bridgeVersion: version,
                port: snapshot.port,
                servers: snapshot.servers
            )
            return Self.jsonResponse(status: .ok, value: payload)
        }

        // Expose `/mcp/<id>` and any subpaths (`/mcp/<id>/...`) across Streamable HTTP methods.
        let methods: [HTTPRequest.Method] = [.post, .get, .delete, .options]
        for method in methods {
            router.on("/mcp/:id", method: method) { [weak self] request, context -> Response in
                guard let self else {
                    return Self.jsonError(status: .serviceUnavailable, message: "Bridge unavailable")
                }
                return await self.handleMCPProxy(request: request, context: context, extraPath: "")
            }

            router.on("/mcp/:id/**", method: method) { [weak self] request, context -> Response in
                guard let self else {
                    return Self.jsonError(status: .serviceUnavailable, message: "Bridge unavailable")
                }
                let id = context.parameters.get("id") ?? ""
                let prefix = "/mcp/\(id)"
                let fullPath = request.uri.path
                let extra = fullPath.hasPrefix(prefix) ? String(fullPath.dropFirst(prefix.count)) : ""
                return await self.handleMCPProxy(request: request, context: context, extraPath: extra)
            }
        }

        return router
    }

    // MARK: - Security Validation

    private static func validateSecurity(request: Request, expectedToken: String) -> Response? {
        if let host = request.head.authority, !isLoopbackHost(host) {
            return jsonError(status: .forbidden, message: "Forbidden host")
        }

        let authHeader = request.headers[.authorization]
        guard BridgeTokenStore.authorizationHeader(authHeader, matches: expectedToken) else {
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
        return hostOnly == "127.0.0.1" || hostOnly == "localhost" || hostOnly == "[::1]"
    }

    // MARK: - MCP Reverse Proxy

    private func handleMCPProxy(
        request: Request,
        context: BasicRequestContext,
        extraPath: String
    ) async -> Response {
        let snapshot = await snapshotProvider()
        if let rejection = Self.validateSecurity(request: request, expectedToken: snapshot.bearerToken) {
            return rejection
        }

        guard let serverID = context.parameters.get("id"), !serverID.isEmpty else {
            return Self.jsonError(status: .notFound, message: "Missing server ID")
        }

        guard snapshot.configuredIDs.contains(serverID) else {
            return Self.jsonError(status: .notFound, message: "Unknown MCP server '\(serverID)'")
        }

        guard let upstreamPort = snapshot.runningPortsByID[serverID] else {
            return Self.jsonError(status: .serviceUnavailable, message: "MCP server '\(serverID)' is not running")
        }

        var targetURL = "http://127.0.0.1:\(upstreamPort)/mcp\(extraPath)"
        if let query = request.uri.query, !query.isEmpty {
            targetURL += "?\(query)"
        }

        var upstreamRequest = HTTPClientRequest(url: targetURL)
        upstreamRequest.method = Self.nioMethod(from: request.method)

        let hopByHopHeaders: Set<String> = [
            "host",
            "authorization",
            "connection",
            "keep-alive",
            "proxy-authenticate",
            "proxy-authorization",
            "te",
            "trailers",
            "transfer-encoding",
            "upgrade",
            "content-length",
        ]

        for field in request.headers {
            let lower = field.name.rawName.lowercased()
            guard !hopByHopHeaders.contains(lower) else { continue }
            upstreamRequest.headers.add(name: field.name.rawName, value: field.value)
        }

        if request.method != .get && request.method != .head {
            do {
                let bodyBuffer = try await request.body.collect(upTo: 16 * 1024 * 1024)
                if bodyBuffer.readableBytes > 0 {
                    upstreamRequest.body = .bytes(bodyBuffer)
                }
            } catch {
                return Self.jsonError(status: .badRequest, message: "Failed to read request body: \(error.localizedDescription)")
            }
        }

        do {
            let upstreamResponse = try await httpClient.execute(upstreamRequest, timeout: .seconds(300))
            let status = HTTPResponse.Status(code: Int(upstreamResponse.status.code))

            var responseHeaders = HTTPFields()
            for (name, value) in upstreamResponse.headers {
                let lower = name.lowercased()
                guard !hopByHopHeaders.contains(lower) else { continue }
                if let fieldName = HTTPField.Name(name) {
                    responseHeaders.append(HTTPField(name: fieldName, value: value))
                }
            }

            let contentType = upstreamResponse.headers.first(name: "content-type")?.lowercased() ?? ""
            if contentType.contains("text/event-stream") {
                let streamBody = ResponseBody { writer in
                    for try await chunk in upstreamResponse.body {
                        try await writer.write(chunk)
                    }
                    try await writer.finish(nil)
                }
                return Response(status: status, headers: responseHeaders, body: streamBody)
            } else {
                let bodyBuffer = try await upstreamResponse.body.collect(upTo: 16 * 1024 * 1024)
                return Response(status: status, headers: responseHeaders, body: .init(byteBuffer: bodyBuffer))
            }
        } catch {
            return Self.jsonError(status: .badGateway, message: "Upstream gateway error: \(error.localizedDescription)")
        }
    }

    // MARK: - Helpers

    private static func nioMethod(from method: HTTPRequest.Method) -> HTTPMethod {
        switch method {
        case .get: .GET
        case .post: .POST
        case .put: .PUT
        case .delete: .DELETE
        case .patch: .PATCH
        case .head: .HEAD
        case .options: .OPTIONS
        default: .RAW(value: method.rawValue)
        }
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
}
