import AppKit
import SwiftUI

/// Main AppKit split view controller hosting the sidebar and log detail SwiftUI leaves
/// and presenting AppKit sheets for adding/editing/importing servers and configuring bridge settings.
@MainActor
final class MainViewController: NSSplitViewController {
    private let serversStore: ServersStore
    private let bridgeStore: BridgeStore

    init(serversStore: ServersStore, bridgeStore: BridgeStore) {
        self.serversStore = serversStore
        self.bridgeStore = bridgeStore
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func viewDidLoad() {
        super.viewDidLoad()

        splitView.dividerStyle = .thin

        let sidebarRoot = ServerSidebarView(
            onAddServer: { [weak self] in self?.presentAddServerSheet() },
            onImportServers: { [weak self] in self?.presentImportServersSheet() },
            onEditServer: { [weak self] server in self?.presentEditServerSheet(server) },
            onDeleteServer: { [weak self] server in self?.confirmDeleteServer(server) },
            onOpenSettings: { [weak self] in self?.presentSettingsSheet() }
        )
        .environment(serversStore)
        .environment(bridgeStore)

        let sidebarController = NSHostingController(rootView: sidebarRoot)
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebarItem.minimumThickness = 230
        sidebarItem.maximumThickness = 360
        sidebarItem.canCollapse = false

        let detailRoot = ServerDetailView(
            onAddServer: { [weak self] in self?.presentAddServerSheet() },
            onImportServers: { [weak self] in self?.presentImportServersSheet() },
            onEditServer: { [weak self] server in self?.presentEditServerSheet(server) }
        )
        .environment(serversStore)
        .environment(bridgeStore)

        let detailController = NSHostingController(rootView: detailRoot)
        let detailItem = NSSplitViewItem(viewController: detailController)
        detailItem.minimumThickness = 460

        addSplitViewItem(sidebarItem)
        addSplitViewItem(detailItem)
    }

    // MARK: - AppKit Sheet Presentation

    func presentAddServerSheet() {
        presentEditorSheet(existingServer: nil)
    }

    func presentEditServerSheet(_ server: MCPServerConfig) {
        presentEditorSheet(existingServer: server)
    }

    func presentImportServersSheet() {
        guard let parentWindow = view.window else { return }

        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 580, height: 460),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        sheetWindow.minSize = NSSize(width: 500, height: 360)

        let importView = ImportServersView(
            onDismiss: { [weak parentWindow, weak sheetWindow] in
                guard let parentWindow, let sheetWindow else { return }
                parentWindow.endSheet(sheetWindow)
            }
        )
        .environment(serversStore)
        .environment(bridgeStore)

        let hostingController = NSHostingController(rootView: importView)
        hostingController.sizingOptions = .preferredContentSize
        sheetWindow.contentViewController = hostingController
        parentWindow.beginSheet(sheetWindow)
    }

    func presentSettingsSheet() {
        guard let parentWindow = view.window else { return }

        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 610),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        let settingsView = SettingsView(
            onClose: { [weak parentWindow, weak sheetWindow] in
                guard let parentWindow, let sheetWindow else { return }
                parentWindow.endSheet(sheetWindow)
            }
        )
        .environment(bridgeStore)

        sheetWindow.contentViewController = NSHostingController(rootView: settingsView)
        parentWindow.beginSheet(sheetWindow)
    }

    func confirmDeleteServer(_ server: MCPServerConfig) {
        guard let parentWindow = view.window else {
            serversStore.deleteServer(id: server.id)
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete \"\(server.name)\"?"
        alert.informativeText = "If this MCP server is running, it will be stopped and removed from Warplet Bridge."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true

        alert.beginSheetModal(for: parentWindow) { [weak self] response in
            if response == .alertFirstButtonReturn {
                self?.serversStore.deleteServer(id: server.id)
            }
        }
    }

    private func presentEditorSheet(existingServer: MCPServerConfig?) {
        guard let parentWindow = view.window else { return }

        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: existingServer == nil ? 455 : 340),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        let editorView = ServerEditorView(
            existingServer: existingServer,
            onDismiss: { [weak parentWindow, weak sheetWindow] in
                guard let parentWindow, let sheetWindow else { return }
                parentWindow.endSheet(sheetWindow)
            }
        )
        .environment(serversStore)
        .environment(bridgeStore)

        let hostingController = NSHostingController(rootView: editorView)
        hostingController.sizingOptions = .preferredContentSize
        sheetWindow.contentViewController = hostingController
        parentWindow.beginSheet(sheetWindow)
    }
}
