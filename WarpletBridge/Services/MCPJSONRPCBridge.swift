import Foundation

/// Errors thrown while bridging HTTP MCP requests to a stdio MCP server process.
enum MCPBridgeError: Error, Sendable, Equatable {
    case serverNotRunning
    case invalidJSON(String)
    case missingSessionID
    case unknownSession
    case processExited
    case writeFailed(String)
    case timeout
}

/// Represents a JSON-RPC 2.0 `id` (integer or string) preserved across internal ID rewriting.
enum JSONRPCID: Hashable, Sendable {
    case int(Int64)
    case string(String)

    init?(raw: Any) {
        if let str = raw as? String {
            self = .string(str)
        } else if let num = raw as? NSNumber, CFGetTypeID(num) != CFBooleanGetTypeID() {
            self = .int(num.int64Value)
        } else {
            return nil
        }
    }

    var jsonValue: Any {
        switch self {
        case .int(let value): return value
        case .string(let value): return value
        }
    }
}

/// Pure JSON-RPC 2.0 wire encoding, ID rewriting, and single-parse response classification.
enum JSONRPCWire {
    struct PreparedRequest: Sendable {
        let internalID: Int64
        let originalID: JSONRPCID
        let lineData: Data
        let metadata: MCPTrafficAndSchemaParser.RequestMetadata
    }

    struct RoutedResponse: Sendable {
        let wireData: Data
        let rpcErrorMessage: String?
        let toolReturnedError: Bool
    }

    enum InboundMessage {
        case response(internalID: Int64, rawObject: [String: Any])
        case serverMessage(Data)
        case nonJSON(String)
    }

    static func isRequest(_ message: [String: Any]) -> Bool {
        guard message["method"] is String,
              let rawID = message["id"],
              JSONRPCID(raw: rawID) != nil else {
            return false
        }
        return true
    }

    static func prepareRequest(
        _ message: [String: Any],
        internalID: Int64
    ) throws -> PreparedRequest {
        guard let rawID = message["id"],
              let originalID = JSONRPCID(raw: rawID) else {
            throw MCPBridgeError.invalidJSON("Invalid or missing request id")
        }
        var rewritten = message
        rewritten["id"] = internalID
        let lineData = try serializeJSONLine(rewritten)
        let metadata = MCPTrafficAndSchemaParser.extractRequestMetadata(from: message)
        return PreparedRequest(
            internalID: internalID,
            originalID: originalID,
            lineData: lineData,
            metadata: metadata
        )
    }

    static func serializeJSONLine(_ object: [String: Any]) throws -> Data {
        guard JSONSerialization.isValidJSONObject(object) else {
            throw MCPBridgeError.invalidJSON("Invalid JSON object")
        }
        var data = try JSONSerialization.data(withJSONObject: object, options: [])
        data.append(0x0A)
        return data
    }

    /// Classifies a single stdout line from an MCP stdio process in one JSON parse.
    static func parseStdoutLine(_ lineData: Data) -> InboundMessage {
        guard let parsed = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
            return .nonJSON(String(decoding: lineData, as: UTF8.self))
        }

        if parsed["method"] == nil,
           (parsed["result"] != nil || parsed["error"] != nil),
           let rawID = parsed["id"],
           case .int(let internalID) = JSONRPCID(raw: rawID) {
            return .response(internalID: internalID, rawObject: parsed)
        }

        return .serverMessage(lineData)
    }

    /// Rewrites `id` back to `originalID` and extracts error flags from the already-parsed response object.
    static func finalizeResponse(
        rawObject: [String: Any],
        originalID: JSONRPCID
    ) -> RoutedResponse {
        var restored = rawObject
        restored["id"] = originalID.jsonValue

        let wireData = (try? JSONSerialization.data(withJSONObject: restored, options: [])) ?? Data("{}".utf8)
        let rpcError = MCPTrafficAndSchemaParser.extractJSONRPCErrorMessage(from: rawObject)
        let toolIsError = (rawObject["result"] as? [String: Any])?["isError"] as? Bool ?? false

        return RoutedResponse(
            wireData: wireData,
            rpcErrorMessage: rpcError,
            toolReturnedError: toolIsError
        )
    }
}

/// Manages JSON-RPC framing, ID rewriting, pending requests, bounded SSE streams,
/// and deduplicated initialization for a single `StdioProcess`.
@MainActor
final class MCPJSONRPCBridge {
    private static let sseBufferLimit = 64

    private struct PendingRequest {
        let originalID: JSONRPCID
        let continuation: CheckedContinuation<JSONRPCWire.RoutedResponse, Error>
        let timeoutTask: Task<Void, Never>
    }

    private let process: StdioProcess
    private var nextRequestID: Int64 = 1
    private var pendingRequests: [Int64: PendingRequest] = [:]
    private var sseStreams: [UUID: AsyncStream<Data>.Continuation] = [:]
    private var isClosed = false

    private(set) var isInitialized = false
    private(set) var serverName: String?
    private(set) var serverVersion: String?
    private var inFlightInitializeTask: Task<Void, Error>?

    var onNonJSONStdout: ((String) -> Void)?

    var hasActiveSSEStreams: Bool {
        !sseStreams.isEmpty
    }

    var hasPendingRequests: Bool {
        !pendingRequests.isEmpty
    }

    init(process: StdioProcess) {
        self.process = process
    }

    func sendNotification(_ message: [String: Any]) throws {
        guard !isClosed else { throw MCPBridgeError.processExited }
        let lineData = try JSONRPCWire.serializeJSONLine(message)
        try process.write(lineData)
    }

    func prepareRequest(_ message: [String: Any]) throws -> JSONRPCWire.PreparedRequest {
        guard !isClosed else { throw MCPBridgeError.processExited }
        let internalID = nextRequestID
        nextRequestID += 1
        return try JSONRPCWire.prepareRequest(message, internalID: internalID)
    }

    func sendPreparedRequest(
        _ prepared: JSONRPCWire.PreparedRequest,
        timeout: Duration = .seconds(300)
    ) async throws -> JSONRPCWire.RoutedResponse {
        guard !isClosed else { throw MCPBridgeError.processExited }

        let internalID = prepared.internalID
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !self.isClosed else {
                    continuation.resume(throwing: MCPBridgeError.processExited)
                    return
                }

                let timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard !Task.isCancelled, let self else { return }
                    if let pending = self.pendingRequests.removeValue(forKey: internalID) {
                        pending.continuation.resume(throwing: MCPBridgeError.timeout)
                    }
                }

                self.pendingRequests[internalID] = PendingRequest(
                    originalID: prepared.originalID,
                    continuation: continuation,
                    timeoutTask: timeoutTask
                )

                do {
                    try self.process.write(prepared.lineData) { [weak self] writeError in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                self?.failPendingRequest(
                                    internalID: internalID,
                                    error: MCPBridgeError.writeFailed(writeError.localizedDescription)
                                )
                            }
                        }
                    }
                } catch {
                    self.failPendingRequest(
                        internalID: internalID,
                        error: MCPBridgeError.writeFailed(error.localizedDescription)
                    )
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.failPendingRequest(internalID: internalID, error: CancellationError())
            }
        }
    }

    private func failPendingRequest(internalID: Int64, error: Error) {
        guard let pending = pendingRequests.removeValue(forKey: internalID) else { return }
        pending.timeoutTask.cancel()
        pending.continuation.resume(throwing: error)
    }

    func sendInternalRequest(
        method: String,
        params: [String: Any],
        timeout: Duration = .seconds(25)
    ) async throws -> [String: Any] {
        let message: [String: Any] = [
            "jsonrpc": "2.0",
            "id": nextRequestID,
            "method": method,
            "params": params,
        ]
        let prepared = try prepareRequest(message)
        let response = try await sendPreparedRequest(prepared, timeout: timeout)
        guard let parsed = try? JSONSerialization.jsonObject(with: response.wireData) as? [String: Any] else {
            throw MCPBridgeError.invalidJSON("Server returned non-object JSON response.")
        }
        return parsed
    }

    func ensureInitialized(timeout: Duration = .seconds(25)) async throws {
        if isInitialized { return }
        if let inFlightInitializeTask {
            try await inFlightInitializeTask.value
            return
        }

        let task = Task<Void, Error> { @MainActor [weak self] in
            guard let self else { throw MCPBridgeError.processExited }
            let appVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
            let initParams: [String: Any] = [
                "protocolVersion": "2025-03-26",
                "capabilities": [String: Any](),
                "clientInfo": [
                    "name": "Warplet Bridge",
                    "version": appVersion,
                ],
            ]
            let response = try await self.sendInternalRequest(
                method: "initialize",
                params: initParams,
                timeout: timeout
            )
            if let errorMessage = MCPTrafficAndSchemaParser.extractJSONRPCErrorMessage(from: response) {
                throw MCPBridgeError.invalidJSON(errorMessage)
            }
            if let result = response["result"] as? [String: Any] {
                let info = MCPTrafficAndSchemaParser.extractServerInfo(from: result)
                self.serverName = info.name
                self.serverVersion = info.version
            }
            self.isInitialized = true

            try? self.sendNotification([
                "jsonrpc": "2.0",
                "method": "notifications/initialized",
            ])
        }

        inFlightInitializeTask = task
        do {
            try await task.value
            inFlightInitializeTask = nil
        } catch {
            inFlightInitializeTask = nil
            throw error
        }
    }

    func openSSEStream() -> AsyncStream<Data> {
        let streamID = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(Self.sseBufferLimit)) { continuation in
            self.sseStreams[streamID] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.sseStreams.removeValue(forKey: streamID)
                }
            }
        }
    }

    func handleStdoutLine(_ lineData: Data) {
        switch JSONRPCWire.parseStdoutLine(lineData) {
        case .response(let internalID, let rawObject):
            guard let pending = pendingRequests.removeValue(forKey: internalID) else {
                return
            }
            pending.timeoutTask.cancel()
            let routed = JSONRPCWire.finalizeResponse(
                rawObject: rawObject,
                originalID: pending.originalID
            )
            pending.continuation.resume(returning: routed)

        case .serverMessage(let payload):
            for continuation in sseStreams.values {
                continuation.yield(payload)
            }

        case .nonJSON(let text):
            onNonJSONStdout?(text)
        }
    }

    func close(error: Error = MCPBridgeError.processExited) {
        guard !isClosed else { return }
        isClosed = true

        inFlightInitializeTask?.cancel()
        inFlightInitializeTask = nil

        let pending = pendingRequests
        pendingRequests.removeAll()
        for entry in pending.values {
            entry.timeoutTask.cancel()
            entry.continuation.resume(throwing: error)
        }

        let streams = sseStreams
        sseStreams.removeAll()
        for continuation in streams.values {
            continuation.finish()
        }
    }
}
