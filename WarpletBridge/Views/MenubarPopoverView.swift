import SwiftUI

/// SwiftUI leaf view displayed in the menubar popover on left-click.
struct MenubarPopoverView: View {
    @Environment(ServersStore.self) private var serversStore
    @Environment(BridgeStore.self) private var bridgeStore

    let onOpenMainWindow: () -> Void
    let onSelectServer: (UUID) -> Void

    private var activeServers: [MCPServerConfig] {
        serversStore.servers.filter { serversStore.status(for: $0.id).isActive }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            serverListSection
            Divider()
            footer
        }
        .frame(width: 280)
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(bridgeStore.bridgeStatus.indicatorColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text("Warplet Bridge")
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: "\(BridgeURL.host):\(bridgeStore.port)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Text("\(serversStore.runningServerCount) running")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var serverListSection: some View {
        if activeServers.isEmpty {
            VStack(spacing: 4) {
                Text("No servers running")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if !serversStore.servers.isEmpty {
                    Text("\(serversStore.servers.count) configured")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 20)
        } else {
            ScrollView {
                LazyVStack(spacing: 2) {
                    ForEach(activeServers) { server in
                        MenubarServerRow(
                            server: server,
                            status: serversStore.status(for: server.id),
                            onSelect: { onSelectServer(server.id) },
                            onStop: { serversStore.stopServer(id: server.id) }
                        )
                    }
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 6)
            }
            .frame(maxHeight: 220)
        }
    }

    private var footer: some View {
        HStack {
            Button(action: onOpenMainWindow) {
                Label("Open Warplet Bridge", systemImage: "macwindow")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .font(.callout)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }
}

private struct MenubarServerRow: View {
    let server: MCPServerConfig
    let status: ServerStatus
    let onSelect: () -> Void
    let onStop: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onSelect) {
                HStack(spacing: 8) {
                    if case .starting = status {
                        ProgressView()
                            .controlSize(.mini)
                            .frame(width: 8, height: 8)
                    } else {
                        Circle()
                            .fill(Color.green)
                            .frame(width: 8, height: 8)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        Text(server.name)
                            .font(.callout.weight(.medium))
                            .lineLimit(1)
                        Text(server.endpointPath)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 4)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onStop) {
                Image(systemName: "stop.fill")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .help("Stop \(server.name)")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
