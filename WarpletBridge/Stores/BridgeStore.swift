import Foundation
import Observation

/// `@Observable @MainActor` store owning bridge port, bearer token, HTTP server status, Launch at Login, and presentation mode.
@MainActor
@Observable
final class BridgeStore {
    private static let presentationModeDefaultsKey = "WarpletBridge.presentationMode"

    private(set) var port: Int
    private(set) var bearerToken: String
    private(set) var bridgeStatus: BridgeServerStatus = .stopped
    private(set) var keychainError: BridgeKeychainError?
    private(set) var launchAtLoginError: String?
    private(set) var presentationMode: AppPresentationMode

    private var launchAtLoginRevision = 0

    @ObservationIgnored var onPresentationModeChange: ((AppPresentationMode) -> Void)?

    @ObservationIgnored private let keychain: BridgeKeychain
    @ObservationIgnored private let launchAtLogin: LaunchAtLoginService
    @ObservationIgnored private let servers: ServersStore
    @ObservationIgnored private let httpServer: BridgeHTTPServer
    @ObservationIgnored private let userDefaults: UserDefaults

    init(
        keychain: BridgeKeychain,
        launchAtLogin: LaunchAtLoginService,
        servers: ServersStore,
        httpServer: BridgeHTTPServer,
        userDefaults: UserDefaults = .standard
    ) {
        self.keychain = keychain
        self.launchAtLogin = launchAtLogin
        self.servers = servers
        self.httpServer = httpServer
        self.userDefaults = userDefaults

        if let rawMode = userDefaults.string(forKey: Self.presentationModeDefaultsKey),
           let savedMode = AppPresentationMode(rawValue: rawMode) {
            self.presentationMode = savedMode
        } else {
            self.presentationMode = .both
        }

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

    func setPresentationMode(_ mode: AppPresentationMode) {
        guard mode != presentationMode else { return }
        presentationMode = mode
        userDefaults.set(mode.rawValue, forKey: Self.presentationModeDefaultsKey)
        onPresentationModeChange?(mode)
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
        httpServer.stop()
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
