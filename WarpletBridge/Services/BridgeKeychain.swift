import Foundation
import Security

/// Reads and writes the bridge Bearer token and listening port in the shared Data Protection Keychain.
final class BridgeKeychain: Sendable {
    static let service = "dev.digitalvibes.warplet.bridge"
    static let tokenAccount = "bridge-token"
    static let portAccount = "bridge-port"
    static let sharedAccessGroup = "5H2ALXUCTU.dev.digitalvibes.warplet.bridge"

    var accessGroup: String { Self.sharedAccessGroup }

    /// Generates a cryptographically random 32-byte URL-safe base64 token (no padding).
    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed with status \(status)")
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// Constant-time validation of an HTTP `Authorization: Bearer <token>` header value.
    static func authorizationHeader(_ header: String?, matches expectedToken: String) -> Bool {
        guard let header, header.hasPrefix("Bearer ") else {
            return false
        }
        let provided = String(header.dropFirst("Bearer ".count))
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

    func loadToken() throws -> String? {
        try readSecret(account: Self.tokenAccount)
    }

    func saveToken(_ token: String) throws {
        try writeSecret(token, account: Self.tokenAccount)
    }

    func loadPort() throws -> Int? {
        guard let raw = try readSecret(account: Self.portAccount),
              let port = Int(raw),
              (1024...65535).contains(port) else {
            return nil
        }
        return port
    }

    func savePort(_ port: Int) throws {
        try writeSecret(String(port), account: Self.portAccount)
    }

    // MARK: - Keychain Primitives

    private func baseQuery(account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: account,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrAccessGroup as String: Self.sharedAccessGroup,
        ]
    }

    private func readSecret(account: String) throws -> String? {
        var query = baseQuery(account: account)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw Self.mapError(status)
        }
        guard let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            throw BridgeKeychainError.invalidEncoding
        }
        return value
    }

    private func writeSecret(_ value: String, account: String) throws {
        guard let data = value.data(using: .utf8) else {
            throw BridgeKeychainError.invalidEncoding
        }

        let matchQuery = baseQuery(account: account)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw Self.mapError(updateStatus)
        }

        var addQuery = matchQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrLabel as String] = "Warplet Bridge"
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw Self.mapError(addStatus)
        }
    }

    private static func mapError(_ status: OSStatus) -> BridgeKeychainError {
        if status == errSecMissingEntitlement {
            return .missingEntitlement
        }
        return .unexpectedStatus(status)
    }
}
