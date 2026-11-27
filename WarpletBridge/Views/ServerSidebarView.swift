import SwiftUI

/// SwiftUI leaf view rendered inside the AppKit sidebar pane of the main split view.
struct ServerSidebarView: View {
    @Environment(ServersStore.self) private var serversStore
    @Environment(BridgeStore.self) private var bridgeStore

    let onAddServer: () -> Void
    let onImportServers: () -> Void
    let onEditServer: (MCPServerConfig) -> Void
    let onDeleteServer: (MCPServerConfig) -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Divider()

            if serversStore.servers.isEmpty {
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
        HStack(spacing: 8) {
            Text("MCP Servers")
                .font(.headline)
            Spacer()
            Button(action: onImportServers) {
                Image(systemName: "square.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .help("Import from Claude, Codex, Cursor...")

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
            Button("Import from Claude, Codex, Cursor...", action: onImportServers)
                .buttonStyle(.link)
                .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var serverList: some View {
        @Bindable var bindableServers = serversStore
        return List(serversStore.servers, selection: $bindableServers.selectedServerID) { server in
            ServerRowView(
                server: server,
                status: serversStore.status(for: server.id),
                onToggle: { serversStore.toggleServer(id: server.id, bridgePort: bridgeStore.port) }
            )
            .tag(server.id)
            .contextMenu {
                if serversStore.status(for: server.id).isActive {
                    Button("Stop") { serversStore.stopServer(id: server.id) }
                    Button("Restart") { serversStore.restartServer(id: server.id, bridgePort: bridgeStore.port) }
                } else {
                    Button("Start") { serversStore.startServer(id: server.id, bridgePort: bridgeStore.port) }
                }
                Divider()
                Button("Edit...") { onEditServer(server) }
                Button("Copy Endpoint URL") {
                    copyToPasteboard(server.endpointURL(port: bridgeStore.port))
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
                .fill(bridgeStore.bridgeStatus.indicatorColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text(bridgeStore.bridgeStatus.sidebarTitle)
                    .font(.caption.weight(.medium))
                Text(verbatim: "\(BridgeURL.host):\(bridgeStore.port)")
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
