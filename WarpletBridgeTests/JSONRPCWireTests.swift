import Foundation
import Testing
@testable import WarpletBridge

@Suite("JSONRPCWire")
struct JSONRPCWireTests {
    @Test("Classifies requests vs notifications")
    func classifyRequestsAndNotifications() {
        #expect(JSONRPCWire.isRequest(["jsonrpc": "2.0", "id": 1, "method": "tools/list"]) == true)
        #expect(JSONRPCWire.isRequest(["jsonrpc": "2.0", "id": "req-abc", "method": "tools/call"]) == true)
        #expect(JSONRPCWire.isRequest(["jsonrpc": "2.0", "method": "notifications/initialized"]) == false)
        #expect(JSONRPCWire.isRequest(["jsonrpc": "2.0", "id": true, "method": "tools/list"]) == false)
    }

    @Test("Rewrites string and integer IDs and restores them in finalizeResponse")
    func rewriteAndRestoreIDs() throws {
        let stringRequest: [String: Any] = [
            "jsonrpc": "2.0",
            "id": "client-42",
            "method": "tools/call",
            "params": ["name": "echo", "arguments": ["text": "hello"]],
        ]
        let prepared = try JSONRPCWire.prepareRequest(stringRequest, internalID: 99)
        #expect(prepared.internalID == 99)
        #expect(prepared.originalID == .string("client-42"))
        #expect(prepared.lineData.last == 0x0A)
        #expect(prepared.metadata.method == "tools/call")
        #expect(prepared.metadata.toolName == "echo")

        let outboundJSON = try #require(
            try JSONSerialization.jsonObject(with: prepared.lineData) as? [String: Any]
        )
        #expect((outboundJSON["id"] as? NSNumber)?.int64Value == 99)

        let rawResponse: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 99,
            "result": ["isError": true, "content": [["type": "text", "text": "boom"]]],
        ]
        let routed = JSONRPCWire.finalizeResponse(rawObject: rawResponse, originalID: prepared.originalID)
        #expect(routed.rpcErrorMessage == nil)
        #expect(routed.toolReturnedError == true)

        let restoredJSON = try #require(
            try JSONSerialization.jsonObject(with: routed.wireData) as? [String: Any]
        )
        #expect(restoredJSON["id"] as? String == "client-42")
    }

    @Test("Parses stdout lines into response, serverMessage, or nonJSON in a single pass")
    func parseStdoutLines() {
        let responseLine = Data(#"{"jsonrpc":"2.0","id":7,"result":{"tools":[]}}"#.utf8)
        if case .response(let id, let obj) = JSONRPCWire.parseStdoutLine(responseLine) {
            #expect(id == 7)
            #expect(obj["result"] != nil)
        } else {
            Issue.record("Expected .response")
        }

        let notificationLine = Data(#"{"jsonrpc":"2.0","method":"notifications/tools/list_changed"}"#.utf8)
        if case .serverMessage(let raw) = JSONRPCWire.parseStdoutLine(notificationLine) {
            #expect(raw == notificationLine)
        } else {
            Issue.record("Expected .serverMessage")
        }

        let logLine = Data("Server listening on stdio".utf8)
        if case .nonJSON(let text) = JSONRPCWire.parseStdoutLine(logLine) {
            #expect(text == "Server listening on stdio")
        } else {
            Issue.record("Expected .nonJSON")
        }
    }
}
