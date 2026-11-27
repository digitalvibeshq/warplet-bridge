import Foundation

/// Constant-time HTTP Bearer token authorization check used by the embedded bridge HTTP server.
enum BridgeAuth {
    /// Validates an HTTP `Authorization: Bearer <token>` header against `expectedToken` in constant time.
    static func authorizationHeader(_ header: String?, matches expectedToken: String) -> Bool {
        guard let header, !expectedToken.isEmpty else {
            return false
        }
        let prefix = "Bearer "
        guard header.count >= prefix.count,
              header.prefix(prefix.count).caseInsensitiveCompare(prefix) == .orderedSame else {
            return false
        }
        let provided = String(header.dropFirst(prefix.count))
        return constantTimeEquals(provided, expectedToken)
    }

    static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let lhsBytes = Array(lhs.utf8)
        let rhsBytes = Array(rhs.utf8)
        guard lhsBytes.count == rhsBytes.count else {
            return false
        }
        var diff: UInt8 = 0
        for (a, b) in zip(lhsBytes, rhsBytes) {
            diff |= a ^ b
        }
        return diff == 0
    }
}
