import Foundation
import Security

/// Manages the local bridge Bearer token and shared Keychain storage readable by Warplet.
enum BridgeTokenStore {
    static let keychainService = "dev.digitalvibes.warplet.bridge"
    static let tokenAccount = "bridge-token"
    static let portAccount = "bridge-port"
    /// Shared Keychain Access Group used when both Warplet and Warplet Bridge are signed by team `5H2ALXUCTU`.
    static let sharedAccessGroup = "5H2ALXUCTU.dev.digitalvibes.warplet.bridge"

    enum StorageMode: String, Sendable {
        case sharedDataProtection = "Shared Keychain (Warplet)"
        case localKeychain = "Local Keychain"
        case ephemeral = "In-Memory (Fallback)"
    }

    struct LoadedToken: Sendable {
        let token: String
        let mode: StorageMode
    }

    /// Generates a cryptographically random 32-byte URL-safe base64 token (no padding).
    static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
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

    /// Loads the existing bearer token from Keychain, or generates and saves a new one.
    static func loadOrCreateToken() -> LoadedToken {
        if let existing = readSecret(account: tokenAccount, useSharedDataProtection: true) {
            return LoadedToken(token: existing, mode: .sharedDataProtection)
        }
        if let existing = readSecret(account: tokenAccount, useSharedDataProtection: false) {
            return LoadedToken(token: existing, mode: .localKeychain)
        }

        let newToken = generateToken()
        let mode = saveToken(newToken)
        return LoadedToken(token: newToken, mode: mode)
    }

    /// Saves a bearer token to the shared Data Protection Keychain when entitled, falling back to local Keychain.
    @discardableResult
    static func saveToken(_ token: String) -> StorageMode {
        if writeSecret(token, account: tokenAccount, useSharedDataProtection: true) {
            return .sharedDataProtection
        }
        if writeSecret(token, account: tokenAccount, useSharedDataProtection: false) {
            return .localKeychain
        }
        return .ephemeral
    }

    /// Saves the currently configured bridge port alongside the token in Keychain for discovery.
    static func savePort(_ port: Int) {
        let value = String(port)
        if !writeSecret(value, account: portAccount, useSharedDataProtection: true) {
            _ = writeSecret(value, account: portAccount, useSharedDataProtection: false)
        }
    }

    // MARK: - Keychain Primitives

    private static func baseQuery(account: String, useSharedDataProtection: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: account,
        ]
        if useSharedDataProtection {
            query[kSecUseDataProtectionKeychain as String] = true
            query[kSecAttrAccessGroup as String] = sharedAccessGroup
        }
        return query
    }

    private static func readSecret(account: String, useSharedDataProtection: Bool) -> String? {
        var query = baseQuery(account: account, useSharedDataProtection: useSharedDataProtection)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne

        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let value = String(data: data, encoding: .utf8),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func writeSecret(_ value: String, account: String, useSharedDataProtection: Bool) -> Bool {
        guard let data = value.data(using: .utf8) else { return false }

        let matchQuery = baseQuery(account: account, useSharedDataProtection: useSharedDataProtection)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: data,
        ]

        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecMissingEntitlement {
            return false
        }

        var addQuery = matchQuery
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrLabel as String] = "Warplet Bridge"
        if useSharedDataProtection {
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        }

        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        return addStatus == errSecSuccess
    }
}
