import SwiftUI

/// SwiftUI leaf view rendered inside the AppKit sidebar pane of the main split view.
struct ServerSidebarView: View {
    @Bindable var controller: BridgeAppController
    let onAddServer: () -> Void
    let onEditServer: (MCPServerConfig) -> Void
    let onDeleteServer: (MCPServerConfig) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()

            if controller.servers.isEmpty {
                emptySidebar
            } else {
                serverList
            }

            Divider()

            bridgeFooter
        }
        .frame(minWidth: 230)
    }

    private var headerBar: some View {
        HStack {
            Text("MCP Servers")
                .font(.headline)
            Spacer()
            Button(action: onAddServer) {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .help("Add MCP Server")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var emptySidebar: some View {
        VStack(spacing: 10) {
            Spacer()
            Image(systemName: "server.rack")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("No MCP servers")
                .font(.subheadline.weight(.medium))
            Text("Add a stdio server to expose it over local HTTP.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
            Button("Add Server", action: onAddServer)
                .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var serverList: some View {
        List(controller.servers, selection: $controller.selectedServerID) { server in
            ServerRowView(
                server: server,
                status: controller.status(for: server.id),
                onToggle: { controller.toggleServer(id: server.id) }
            )
            .tag(server.id)
            .contextMenu {
                if controller.status(for: server.id).isActive {
                    Button("Stop") { controller.stopServer(id: server.id) }
                    Button("Restart") { controller.restartServer(id: server.id) }
                } else {
                    Button("Start") { controller.startServer(id: server.id) }
                }
                Divider()
                Button("Edit...") { onEditServer(server) }
                Button("Copy Endpoint URL") {
                    controller.copyToPasteboard(server.endpointURL(port: controller.settings.port))
                }
                Divider()
                Button("Delete", role: .destructive) { onDeleteServer(server) }
            }
        }
        .listStyle(.sidebar)
    }

    private var bridgeFooter: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(bridgeStatusColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text(bridgeStatusTitle)
                    .font(.caption.weight(.medium))
                Text("127.0.0.1:\(controller.settings.port)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(action: onOpenSettings) {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .help("Settings")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var bridgeStatusColor: Color {
        switch controller.bridgeStatus {
        case .listening: .green
        case .starting: .orange
        case .failed: .red
        case .stopped: .secondary
        }
    }

    private var bridgeStatusTitle: String {
        switch controller.bridgeStatus {
        case .listening: "Bridge Active"
        case .starting: "Starting Bridge..."
        case .failed: "Bridge Error"
        case .stopped: "Bridge Stopped"
        }
    }
}

private struct ServerRowView: View {
    let server: MCPServerConfig
    let status: ServerStatus
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            statusIndicator

            VStack(alignment: .leading, spacing: 2) {
                Text(server.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Text(server.endpointPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button(action: onToggle) {
                Image(systemName: status.isActive ? "stop.fill" : "play.fill")
                    .font(.caption)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .help(status.isActive ? "Stop \(server.name)" : "Start \(server.name)")
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch status {
        case .running:
            Circle()
                .fill(Color.green)
                .frame(width: 8, height: 8)
        case .starting, .stopping:
            ProgressView()
                .controlSize(.mini)
                .frame(width: 8, height: 8)
        case .failed:
            Circle()
                .fill(Color.red)
                .frame(width: 8, height: 8)
        case .stopped:
            Circle()
                .fill(Color.secondary.opacity(0.45))
                .frame(width: 8, height: 8)
        }
    }
}
