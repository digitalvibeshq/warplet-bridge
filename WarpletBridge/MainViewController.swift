import AppKit
import SwiftUI

/// Main AppKit split view controller coordinating the MCP server sidebar, live log panel,
/// and AppKit-presented sheets for adding/editing servers and configuring bridge settings.
@MainActor
final class MainViewController: NSSplitViewController {
    private let controller: BridgeAppController

    init(controller: BridgeAppController) {
        self.controller = controller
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
            controller: controller,
            onAddServer: { [weak self] in self?.presentAddServerSheet() },
            onEditServer: { [weak self] server in self?.presentEditServerSheet(server) },
            onDeleteServer: { [weak self] server in self?.confirmDeleteServer(server) },
            onOpenSettings: { [weak self] in self?.presentSettingsSheet() }
        )
        let sidebarController = NSHostingController(rootView: sidebarRoot)
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarController)
        sidebarItem.minimumThickness = 230
        sidebarItem.maximumThickness = 360
        sidebarItem.canCollapse = false

        let detailRoot = ServerLogView(
            controller: controller,
            onAddServer: { [weak self] in self?.presentAddServerSheet() },
            onAddSampleServer: { [weak self] in self?.addSampleSafariDriverServer() },
            onEditServer: { [weak self] server in self?.presentEditServerSheet(server) }
        )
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

    func presentSettingsSheet() {
        guard let parentWindow = view.window else { return }

        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        let settingsView = SettingsView(
            controller: controller,
            onClose: { [weak parentWindow, weak sheetWindow] in
                guard let parentWindow, let sheetWindow else { return }
                parentWindow.endSheet(sheetWindow)
            }
        )
        sheetWindow.contentViewController = NSHostingController(rootView: settingsView)
        parentWindow.beginSheet(sheetWindow)
    }

    func confirmDeleteServer(_ server: MCPServerConfig) {
        guard let parentWindow = view.window else {
            controller.deleteServer(id: server.id)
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
                self?.controller.deleteServer(id: server.id)
            }
        }
    }

    private func addSampleSafariDriverServer() {
        let sample = MCPServerConfig(
            id: "safaridriver",
            name: "Safari Driver",
            command: "/usr/bin/safaridriver --mcp"
        )
        controller.addServer(sample)
    }

    private func presentEditorSheet(existingServer: MCPServerConfig?) {
        guard let parentWindow = view.window else { return }

        let sheetWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )

        let existingIDs = Set(controller.servers.map(\.id))
        let editorView = ServerEditorView(
            existingServer: existingServer,
            bridgePort: controller.settings.port,
            existingIDs: existingIDs,
            onCancel: { [weak parentWindow, weak sheetWindow] in
                guard let parentWindow, let sheetWindow else { return }
                parentWindow.endSheet(sheetWindow)
            },
            onSave: { [weak self, weak parentWindow, weak sheetWindow] updated in
                if let existingServer {
                    self?.controller.updateServer(originalID: existingServer.id, updated: updated)
                } else {
                    self?.controller.addServer(updated)
                }
                if let parentWindow, let sheetWindow {
                    parentWindow.endSheet(sheetWindow)
                }
            }
        )
        sheetWindow.contentViewController = NSHostingController(rootView: editorView)
        parentWindow.beginSheet(sheetWindow)
    }
}
