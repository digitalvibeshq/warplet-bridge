import AppKit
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
        .frame(minWidth: 235)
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
        return TimelineView(.periodic(from: .now, by: 5)) { context in
            List(serversStore.servers, selection: $bindableServers.selectedServerID) { server in
                ServerRowView(
                    server: server,
                    status: serversStore.status(for: server.id),
                    iconData: serversStore.iconData(for: server.id),
                    toolCount: serversStore.capabilities(for: server.id)?.tools.count,
                    isInspecting: serversStore.isInspecting(serverID: server.id),
                    callsPerMinute: serversStore.recentCallsPerMinute(for: server.id, now: context.date),
                    crashCount: serversStore.crashCount(for: server.id),
                    isRestarting: serversStore.restartingAt(for: server.id) != nil,
                    onToggle: { serversStore.toggleServer(id: server.id) }
                )
                .tag(server.id)
                .contextMenu {
                    if serversStore.status(for: server.id).isActive {
                        Button("Stop") { serversStore.stopServer(id: server.id) }
                        Button("Restart") { serversStore.restartServer(id: server.id) }
                    } else {
                        Button("Start") { serversStore.startServer(id: server.id) }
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
    }

    private var bridgeFooter: some View {
        let connectedText = formatFooterConnectedClients(serversStore.allConnectedClientNames)

        return HStack(spacing: 8) {
            Circle()
                .fill(bridgeStore.bridgeStatus.indicatorColor)
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(bridgeStore.bridgeStatus.sidebarTitle)
                        .font(.caption.weight(.medium))
                    if let connectedText {
                        Text("· \(connectedText)")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.green)
                            .lineLimit(1)
                    }
                }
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
    let iconData: Data?
    let toolCount: Int?
    let isInspecting: Bool
    let callsPerMinute: Int
    let crashCount: Int
    let isRestarting: Bool
    let onToggle: () -> Void

    @State private var isHovering = false

    // Decoding on every body pass yields a new NSImage, which SwiftUI cross-fades as a changed image.
    private static let iconCache = NSCache<NSData, NSImage>()

    private var iconImage: NSImage? {
        guard let iconData else { return nil }
        let key = iconData as NSData
        if let cached = Self.iconCache.object(forKey: key) { return cached }
        guard let image = NSImage(data: iconData) else { return nil }
        Self.iconCache.setObject(image, forKey: key)
        return image
    }

    var body: some View {
        HStack(spacing: 9) {
            iconBadge

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(server.name)
                        .font(.body.weight(.medium))
                        .lineLimit(1)

                    if crashCount > 0 {
                        Text("\(crashCount)")
                            .font(.system(size: 9, weight: .semibold, design: .rounded))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.orange.opacity(0.22), in: Capsule())
                            .foregroundStyle(.orange)
                            .help("\(crashCount) unexpected \(crashCount == 1 ? "crash" : "crashes")")
                    }
                }

                Text(subtitleText)
                    .font(.caption)
                    .foregroundStyle(subtitleColor)
                    .lineLimit(1)
            }

            Spacer(minLength: 4)

            Button(action: onToggle) {
                Image(systemName: (status.isActive || isRestarting) ? "stop.fill" : "play.fill")
                    .font(.caption)
                    .frame(width: 20, height: 20)
            }
            .buttonStyle(.borderless)
            .help((status.isActive || isRestarting) ? "Stop \(server.name)" : "Start \(server.name)")
            .opacity(isHovering ? 1 : 0)
            .allowsHitTesting(isHovering)
            .animation(.easeInOut(duration: 0.12), value: isHovering)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
    }

    private var iconBadge: some View {
        ZStack(alignment: .bottomTrailing) {
            if let icon = iconImage {
                Image(nsImage: icon)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 26, height: 26)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            } else {
                let tint = serverMonogramColor(for: server.slug)
                let letter = String(server.name.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(tint.opacity(0.18))
                    .frame(width: 26, height: 26)
                    .overlay {
                        Text(letter.isEmpty ? "M" : letter)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(tint)
                    }
            }

            statusDot
                .offset(x: 2, y: 2)
        }
        .frame(width: 28, height: 28)
    }

    @ViewBuilder
    private var statusDot: some View {
        let dotColor: Color = {
            if isRestarting { return .orange }
            switch status {
            case .running: return .green
            case .starting, .stopping: return .orange
            case .failed: return .red
            case .stopped: return .secondary
            }
        }()

        Circle()
            .fill(dotColor)
            .frame(width: 8, height: 8)
            .overlay(
                Circle()
                    .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)
            )
    }

    private var subtitleText: String {
        if isRestarting {
            return "Restarting..."
        }
        switch status {
        case .running:
            var parts: [String] = []
            if let toolCount {
                parts.append("\(toolCount) \(toolCount == 1 ? "tool" : "tools")")
            } else if isInspecting {
                parts.append("Inspecting...")
            } else {
                parts.append("Running")
            }
            if callsPerMinute > 0 {
                parts.append("\(callsPerMinute) \(callsPerMinute == 1 ? "call" : "calls")/min")
            }
            return parts.joined(separator: " · ")
        case .starting:
            return "Starting..."
        case .stopping:
            return "Stopping..."
        case .failed:
            return crashCount > 0 ? "Crashed (\(crashCount))" : "Failed"
        case .stopped:
            if let toolCount, toolCount > 0 {
                return "\(toolCount) \(toolCount == 1 ? "tool" : "tools") · Stopped"
            }
            return "Stopped"
        }
    }

    private var subtitleColor: Color {
        if isRestarting { return .orange }
        if case .failed = status { return .red }
        return .secondary
    }
}
