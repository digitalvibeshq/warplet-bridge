import Foundation
import Observation

/// `@Observable @MainActor` store owning bridge port, bearer token, HTTP server status, and Launch at Login.
@MainActor
@Observable
final class BridgeStore {
    private(set) var port: Int
    private(set) var bearerToken: String
    private(set) var bridgeStatus: BridgeServerStatus = .stopped
    private(set) var keychainError: BridgeKeychainError?
    private(set) var launchAtLoginError: String?

    private var launchAtLoginRevision = 0

    @ObservationIgnored private let keychain: BridgeKeychain
    @ObservationIgnored private let launchAtLogin: LaunchAtLoginService
    @ObservationIgnored private let servers: ServersStore
    @ObservationIgnored private let httpServer: BridgeHTTPServer

    init(
        keychain: BridgeKeychain,
        launchAtLogin: LaunchAtLoginService,
        servers: ServersStore,
        httpServer: BridgeHTTPServer
    ) {
        self.keychain = keychain
        self.launchAtLogin = launchAtLogin
        self.servers = servers
        self.httpServer = httpServer

        var firstKeychainError: BridgeKeychainError?

        do {
            if let existingToken = try keychain.loadToken() {
                self.bearerToken = existingToken
            } else {
                let generated = BridgeKeychain.generateToken()
                self.bearerToken = generated
                try keychain.saveToken(generated)
            }
        } catch let error as BridgeKeychainError {
            self.bearerToken = BridgeKeychain.generateToken()
            firstKeychainError = error
        } catch {
            self.bearerToken = BridgeKeychain.generateToken()
        }

        do {
            if let savedPort = try keychain.loadPort() {
                self.port = savedPort
            } else {
                self.port = BridgeURL.defaultPort
                try keychain.savePort(BridgeURL.defaultPort)
            }
        } catch let error as BridgeKeychainError {
            self.port = BridgeURL.defaultPort
            if firstKeychainError == nil {
                firstKeychainError = error
            }
        } catch {
            self.port = BridgeURL.defaultPort
        }

        self.keychainError = firstKeychainError
        self.httpServer.onStatusChange = { [weak self] status in
            self?.bridgeStatus = status
        }
    }

    var keychainAccessGroup: String {
        keychain.accessGroup
    }

    // MARK: - Launch at Login (Computed from LaunchAtLoginService)

    var startOnLaunch: Bool {
        _ = launchAtLoginRevision
        return launchAtLogin.isEnabled
    }

    var launchAtLoginState: LaunchAtLoginState {
        _ = launchAtLoginRevision
        return launchAtLogin.state
    }

    func setStartOnLaunch(_ enabled: Bool) {
        do {
            try launchAtLogin.setEnabled(enabled)
            launchAtLoginError = nil
        } catch {
            launchAtLoginError = error.localizedDescription
        }
        launchAtLoginRevision += 1
    }

    // MARK: - HTTP Server & Credentials

    func start() {
        httpServer.start(port: port) {
            await self.makeRoutingSnapshot()
        }
    }

    func restart() {
        httpServer.stop()
        start()
    }

    func shutdown() {
        httpServer.shutdownClient()
    }

    func updatePort(_ newPort: Int) {
        guard (1024...65535).contains(newPort), newPort != port else { return }
        port = newPort
        do {
            try keychain.savePort(newPort)
            keychainError = nil
        } catch let error as BridgeKeychainError {
            keychainError = error
        } catch {
            // Non-keychain errors not expected here.
        }
        restart()
    }

    func regenerateToken() {
        let newToken = BridgeKeychain.generateToken()
        bearerToken = newToken
        do {
            try keychain.saveToken(newToken)
            keychainError = nil
        } catch let error as BridgeKeychainError {
            keychainError = error
        } catch {
            // Non-keychain errors not expected here.
        }
    }

    // MARK: - Snapshot

    private func makeRoutingSnapshot() -> BridgeRoutingSnapshot {
        BridgeRoutingSnapshot(
            port: port,
            bearerToken: bearerToken,
            servers: servers.snapshotEntries()
        )
    }
}
