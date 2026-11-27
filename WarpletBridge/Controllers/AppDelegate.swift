import AppKit
import Sparkle
import SwiftUI

/// AppKit composition root owning the stores, menubar status item, popover, and main window.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSPopoverDelegate {
    private let serversStore: ServersStore
    private let bridgeStore: BridgeStore
    private var statusItem: NSStatusItem?
    private var statusPopover: NSPopover?
    private var popoverEventMonitor: Any?
    private var window: NSWindow?
    private var mainViewController: MainViewController?
    private var signalSources: [DispatchSourceSignal] = []
    private let updaterController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: nil,
        userDriverDelegate: nil
    )

    override init() {
        let configFile = ServerConfigFile()
        let shell = ShellEnvironment()
        let processManager = MCPProcessManager(shell: shell)
        let configImporter = MCPConfigImporter()
        let iconService = ServerIconService()
        let crashNotifier = CrashNotificationService()
        let serversStore = ServersStore(
            configFile: configFile,
            processManager: processManager,
            configImporter: configImporter,
            iconService: iconService,
            crashNotifier: crashNotifier
        )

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
        bridgeStore.onPresentationModeChange = { [weak self] mode in
            self?.applyPresentationMode(mode, preserveWindowFocus: true)
        }
        applyPresentationMode(bridgeStore.presentationMode, preserveWindowFocus: false)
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
        removePopoverEventMonitor()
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

    // MARK: - Presentation Mode (Dock / Menubar)

    private func applyPresentationMode(_ mode: AppPresentationMode, preserveWindowFocus: Bool) {
        if mode.showsMenuBarItem {
            if statusItem == nil {
                setupStatusItem()
            }
        } else {
            teardownStatusItem()
        }

        let targetPolicy: NSApplication.ActivationPolicy = mode.showsDockIcon ? .regular : .accessory
        if NSApp.activationPolicy() != targetPolicy {
            NSApp.setActivationPolicy(targetPolicy)
        }

        if preserveWindowFocus {
            // Changing activation policy can deactivate the app; keep the window/Settings sheet frontmost.
            NSRunningApplication.current.activate(options: [.activateAllWindows])
            NSApp.activate()
            window?.orderFrontRegardless()
        }
    }

    // MARK: - Menubar Status Item & Popover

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

    private func teardownStatusItem() {
        closeStatusPopover()
        statusPopover = nil
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else {
            toggleStatusPopover(for: sender)
            return
        }

        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            closeStatusPopover()
            presentStatusMenu(for: sender)
        } else {
            toggleStatusPopover(for: sender)
        }
    }

    private func toggleStatusPopover(for button: NSStatusBarButton) {
        if let popover = statusPopover, popover.isShown {
            closeStatusPopover()
            return
        }

        let popover = makeStatusPopover()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
        installPopoverEventMonitor()
    }

    private func makeStatusPopover() -> NSPopover {
        if let existing = statusPopover {
            return existing
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self

        let rootView = MenubarPopoverView(
            onOpenMainWindow: { [weak self] in
                self?.closeStatusPopover()
                DispatchQueue.main.async {
                    self?.showMainWindow()
                }
            },
            onSelectServer: { [weak self] serverID in
                guard let self else { return }
                self.serversStore.selectedServerID = serverID
                self.closeStatusPopover()
                DispatchQueue.main.async {
                    self.showMainWindow()
                }
            }
        )
        .environment(serversStore)
        .environment(bridgeStore)

        let hostingController = NSHostingController(rootView: rootView)
        hostingController.sizingOptions = .preferredContentSize
        popover.contentViewController = hostingController
        statusPopover = popover
        return popover
    }

    private func closeStatusPopover() {
        statusPopover?.performClose(nil)
        removePopoverEventMonitor()
    }

    private func installPopoverEventMonitor() {
        removePopoverEventMonitor()
        popoverEventMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.closeStatusPopover()
            }
        }
    }

    private func removePopoverEventMonitor() {
        if let monitor = popoverEventMonitor {
            NSEvent.removeMonitor(monitor)
            popoverEventMonitor = nil
        }
    }

    func popoverDidClose(_ notification: Notification) {
        removePopoverEventMonitor()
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

        let updatesItem = NSMenuItem(title: "Check for Updates...", action: #selector(checkForUpdates(_:)), keyEquivalent: "")
        updatesItem.target = self
        menu.addItem(updatesItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit Warplet Bridge", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        let anchorY = button.isFlipped ? button.bounds.height + 4 : 0
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: anchorY), in: button)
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
        window.collectionBehavior.insert(.moveToActiveSpace)
        window.delegate = self
        window.setFrameAutosaveName("WarpletBridgeMainWindow")
        window.center()

        self.mainViewController = viewController
        self.window = window
    }

    func showMainWindow() {
        closeStatusPopover()
        if window == nil {
            setupMainWindow()
        }
        guard let window else { return }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSRunningApplication.current.activate(options: [.activateAllWindows])
        NSApp.activate()
        window.orderFrontRegardless()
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

    @objc func openImportServers(_ sender: Any?) {
        showMainWindow()
        mainViewController?.presentImportServersSheet()
    }

    @objc func openSettings(_ sender: Any?) {
        showMainWindow()
        mainViewController?.presentSettingsSheet()
    }

    @objc func checkForUpdates(_ sender: Any?) {
        updaterController.checkForUpdates(sender)
    }

    @objc func openWarpletWebsite(_ sender: Any?) {
        NSWorkspace.shared.open(WarpletLinks.websiteURL)
    }

    @objc func openWarpletAppStore(_ sender: Any?) {
        NSWorkspace.shared.open(WarpletLinks.appStoreURL)
    }

    @objc func openWarpletGuides(_ sender: Any?) {
        NSWorkspace.shared.open(WarpletLinks.guidesURL)
    }
}
