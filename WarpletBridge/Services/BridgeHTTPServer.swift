import AsyncHTTPClient
import Foundation
import HTTPTypes
import Hummingbird
import NIOCore
import NIOHTTP1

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

/// Localhost Hummingbird HTTP server (`127.0.0.1:<port>`) exposing `/servers` and `/mcp/<slug>`.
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

    private struct ProxyHandler: Sendable {
        private static let hopByHopHeaders: Set<String> = [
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

        let httpClient: HTTPClient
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
                    await handleMCPProxy(request: request, context: context)
                }
                router.on("/mcp/:slug/**", method: method) { request, context in
                    await handleMCPProxy(request: request, context: context)
                }
            }

            return router
        }

        private func handleMCPProxy(request: Request, context: BasicRequestContext) async -> Response {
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

            guard let upstreamPort = server.status.internalPort else {
                return Self.jsonError(status: .serviceUnavailable, message: "MCP server '\(slug)' is not running")
            }

            let prefix = "/mcp/\(slug)"
            let fullPath = request.uri.path
            let extraPath = fullPath.hasPrefix(prefix) ? String(fullPath.dropFirst(prefix.count)) : ""

            var targetURL = "\(BridgeURL.base(port: upstreamPort))/mcp\(extraPath)"
            if let query = request.uri.query, !query.isEmpty {
                targetURL += "?\(query)"
            }

            var upstreamRequest = HTTPClientRequest(url: targetURL)
            upstreamRequest.method = HTTPMethod(rawValue: request.method.rawValue)

            for field in request.headers {
                let lower = field.name.rawName.lowercased()
                guard !Self.hopByHopHeaders.contains(lower) else { continue }
                upstreamRequest.headers.add(name: field.name.rawName, value: field.value)
            }

            if request.method != .get && request.method != .head {
                upstreamRequest.body = .stream(request.body, length: .unknown)
            }

            do {
                let upstreamResponse = try await httpClient.execute(upstreamRequest, timeout: .seconds(300))
                let status = HTTPResponse.Status(code: Int(upstreamResponse.status.code))

                var responseHeaders = HTTPFields()
                for (name, value) in upstreamResponse.headers {
                    let lower = name.lowercased()
                    guard !Self.hopByHopHeaders.contains(lower) else { continue }
                    if let fieldName = HTTPField.Name(name) {
                        responseHeaders.append(HTTPField(name: fieldName, value: value))
                    }
                }

                return Response(
                    status: status,
                    headers: responseHeaders,
                    body: ResponseBody(asyncSequence: upstreamResponse.body)
                )
            } catch {
                return Self.jsonError(status: .badGateway, message: "Upstream gateway error: \(error.localizedDescription)")
            }
        }

        private static func validateSecurity(request: Request, expectedToken: String) -> Response? {
            if let host = request.head.authority, !isLoopbackHost(host) {
                return jsonError(status: .forbidden, message: "Forbidden host")
            }

            let authHeader = request.headers[.authorization]
            guard BridgeKeychain.authorizationHeader(authHeader, matches: expectedToken) else {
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
    }

    private let httpClient: HTTPClient
    private var serverTask: Task<Void, Never>?

    var onStatusChange: ((BridgeServerStatus) -> Void)?

    init() {
        var config = HTTPClient.Configuration()
        config.timeout = .init(connect: .seconds(10), read: .seconds(300))
        config.redirectConfiguration = .disallow
        self.httpClient = HTTPClient(eventLoopGroupProvider: .singleton, configuration: config)
    }

    func start(port: Int, snapshotProvider: @escaping @Sendable () async -> BridgeRoutingSnapshot) {
        stop()
        onStatusChange?(.starting)

        let proxy = ProxyHandler(httpClient: httpClient, snapshotProvider: snapshotProvider)
        let router = proxy.buildRouter()
        let app = Application(
            router: router,
            configuration: .init(address: .hostname(BridgeURL.host, port: port)),
            onServerRunning: { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.onStatusChange?(.listening(port: port))
                }
            }
        )

        serverTask = Task { [weak self] in
            do {
                try await app.runService()
                if !Task.isCancelled {
                    self?.onStatusChange?(.stopped)
                }
            } catch is CancellationError {
                self?.onStatusChange?(.stopped)
            } catch {
                self?.onStatusChange?(.failed(error.localizedDescription))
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
}
