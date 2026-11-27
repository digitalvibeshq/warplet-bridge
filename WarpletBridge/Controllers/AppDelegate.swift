import AppKit

/// AppKit composition root owning the stores, menubar status item, and main window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let serversStore: ServersStore
    private let bridgeStore: BridgeStore
    private var statusItem: NSStatusItem?
    private var window: NSWindow?
    private var mainViewController: MainViewController?
    private var signalSources: [DispatchSourceSignal] = []

    override init() {
        let configFile = ServerConfigFile()
        let shell = ShellEnvironment()
        let processManager = MCPProcessManager(shell: shell)
        let serversStore = ServersStore(configFile: configFile, processManager: processManager)

        let keychain = BridgeKeychain()
        let launchAtLogin = LaunchAtLoginService()
        let httpServer = BridgeHTTPServer(processManager: processManager)
        let bridgeStore = BridgeStore(
            keychain: keychain,
            launchAtLogin: launchAtLogin,
            servers: serversStore,
            httpServer: httpServer
        )

        self.serversStore = serversStore
        self.bridgeStore = bridgeStore
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = MainMenu.make()
        installTerminationSignalHandlers()
        setupStatusItem()
        setupMainWindow()
        bridgeStore.start()
        serversStore.startAutoStartServers(bridgePort: bridgeStore.port)
        showMainWindow()
    }

    private func installTerminationSignalHandlers() {
        signal(SIGPIPE, SIG_IGN)
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler {
                NSApp.terminate(nil)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        bridgeStore.shutdown()
        serversStore.shutdownAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    // MARK: - Menubar Status Item

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            let image = NSImage(
                systemSymbolName: "cable.connector.horizontal",
                accessibilityDescription: "Warplet Bridge"
            )
            image?.isTemplate = true
            button.image = image
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            button.toolTip = "Warplet Bridge"
        }
        statusItem = item
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            showMainWindow()
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            presentStatusMenu(for: sender)
        } else {
            showMainWindow()
        }
    }

    private func presentStatusMenu(for button: NSStatusBarButton) {
        let menu = NSMenu()

        let statusLine: String
        switch bridgeStore.bridgeStatus {
        case .listening(let port):
            statusLine = "Bridge: \(BridgeURL.host):\(port) (\(serversStore.runningServerCount) running)"
        case .starting:
            statusLine = "Bridge: Starting..."
        case .failed:
            statusLine = "Bridge: Error"
        case .stopped:
            statusLine = "Bridge: Stopped"
        }

        let statusHeader = NSMenuItem(title: statusLine, action: nil, keyEquivalent: "")
        statusHeader.isEnabled = false
        menu.addItem(statusHeader)
        menu.addItem(.separator())

        let openItem = NSMenuItem(title: "Open Warplet Bridge", action: #selector(openMainWindow(_:)), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)

        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings(_:)), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Warplet Bridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem?.menu = menu
        button.performClick(nil)
        statusItem?.menu = nil
    }

    // MARK: - Main Window Management

    private func setupMainWindow() {
        let viewController = MainViewController(serversStore: serversStore, bridgeStore: bridgeStore)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 920, height: 580),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Warplet Bridge"
        window.minSize = NSSize(width: 720, height: 420)
        window.contentViewController = viewController
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.setFrameAutosaveName("WarpletBridgeMainWindow")
        window.center()

        self.mainViewController = viewController
        self.window = window
    }

    func showMainWindow() {
        if window == nil {
            setupMainWindow()
        }
        guard let window else { return }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Menu Actions

    @objc func openMainWindow(_ sender: Any?) {
        showMainWindow()
    }

    @objc func openNewServer(_ sender: Any?) {
        showMainWindow()
        mainViewController?.presentAddServerSheet()
    }

    @objc func openSettings(_ sender: Any?) {
        showMainWindow()
        mainViewController?.presentSettingsSheet()
    }
}
