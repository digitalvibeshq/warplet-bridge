import SwiftUI

/// SwiftUI leaf view rendered inside the AppKit detail pane showing controls and live logs for the selected server.
struct ServerLogView: View {
    @Environment(ServersStore.self) private var serversStore
    @Environment(BridgeStore.self) private var bridgeStore

    let onAddServer: () -> Void
    let onEditServer: (MCPServerConfig) -> Void

    @State private var searchText = ""
    @State private var autoScroll = true
    @State private var copiedEndpoint = false
    @State private var copiedLogs = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        if let server = serversStore.selectedServer {
            selectedServerContent(for: server)
        } else {
            emptyState
        }
    }

    private func selectedServerContent(for server: MCPServerConfig) -> some View {
        let status = serversStore.status(for: server.id)
        let allLogs = serversStore.logs(for: server.id)
        let filteredLogs = filterLogs(allLogs)

        return VStack(spacing: 0) {
            serverHeader(server: server, status: status)
            Divider()
            logToolbar(server: server, totalCount: allLogs.count, visibleCount: filteredLogs.count)
            Divider()
            logStreamView(logs: filteredLogs)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func serverHeader(server: MCPServerConfig, status: ServerStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(server.name)
                            .font(.title3.weight(.semibold))
                        statusBadge(status)
                    }
                    Text(server.command)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .textSelection(.enabled)
                }

                Spacer()

                HStack(spacing: 6) {
                    Button {
                        serversStore.toggleServer(id: server.id, bridgePort: bridgeStore.port)
                    } label: {
                        Label(status.isActive ? "Stop" : "Start", systemImage: status.isActive ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(status.isActive ? .red : .accentColor)
                    .controlSize(.small)

                    Button {
                        serversStore.restartServer(id: server.id, bridgePort: bridgeStore.port)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!status.isActive)
                    .help("Restart Server")

                    Button {
                        onEditServer(server)
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Edit Server")
                }
            }

            HStack(spacing: 8) {
                let url = server.endpointURL(port: bridgeStore.port)
                Text(url)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                    .textSelection(.enabled)

                Button {
                    copyToPasteboard(url)
                    copiedEndpoint = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedEndpoint = false
                    }
                } label: {
                    Label(copiedEndpoint ? "Copied" : "Copy URL", systemImage: copiedEndpoint ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)

                if case .failed(let reason) = status {
                    Spacer()
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(1)
                } else if case .running(let pid, _) = status {
                    Spacer()
                    Text("PID \(pid)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if let saveError = serversStore.saveError {
                Text("Could not save configuration: \(saveError)")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func logToolbar(server: MCPServerConfig, totalCount: Int, visibleCount: Int) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Filter logs...", text: $searchText)
                    .textFieldStyle(.plain)
                    .font(.caption)
                if !searchText.isEmpty {
                    Button {
                        searchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            .frame(maxWidth: 260)

            Text(searchText.isEmpty ? "\(totalCount) lines" : "\(visibleCount) of \(totalCount) lines")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Toggle("Auto-scroll", isOn: $autoScroll)
                .toggleStyle(.checkbox)
                .font(.caption)

            Button {
                let text = serversStore.logs(for: server.id)
                    .map { "[\(Self.timeFormatter.string(from: $0.timestamp))] [\($0.stream.rawValue.uppercased())] \($0.message)" }
                    .joined(separator: "\n")
                copyToPasteboard(text)
                copiedLogs = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedLogs = false
                }
            } label: {
                Label(copiedLogs ? "Copied" : "Copy", systemImage: copiedLogs ? "checkmark" : "doc.on.doc")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(totalCount == 0)

            Button {
                serversStore.clearLogs(for: server.id)
            } label: {
                Label("Clear", systemImage: "trash")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(totalCount == 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
    }

    private func logStreamView(logs: [LogEntry]) -> some View {
        ScrollViewReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                if logs.isEmpty {
                    VStack(spacing: 6) {
                        Text("No log output yet")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text("Start the server to stream supergateway and MCP process logs here.")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 260)
                    .padding()
                } else {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(logs) { entry in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(Self.timeFormatter.string(from: entry.timestamp))
                                    .foregroundStyle(.secondary)
                                Text(streamBadge(entry.stream))
                                    .foregroundStyle(streamColor(entry.stream))
                                    .frame(width: 28, alignment: .leading)
                                Text(entry.message)
                                    .foregroundStyle(entry.stream == .stderr ? Color.orange : Color.primary)
                            }
                            .font(.system(size: 11.5, design: .monospaced))
                            .textSelection(.enabled)
                            .id(entry.id)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(Color(nsColor: .textBackgroundColor))
            .onChange(of: logs.last?.id) { _, lastID in
                guard autoScroll, let lastID else { return }
                proxy.scrollTo(lastID, anchor: .bottom)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "network")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text("Warplet Bridge")
                .font(.title2.weight(.semibold))
            Text("Expose local stdio MCP servers (npx, uvx, or native binaries) over localhost Streamable HTTP.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)

            HStack(spacing: 10) {
                Button("Add MCP Server", action: onAddServer)
                    .buttonStyle(.borderedProminent)
                if !serversStore.servers.contains(where: { $0.slug == "safaridriver" }) {
                    Button("Add Safari Driver Test") {
                        serversStore.addServer(
                            MCPServerConfig(
                                id: UUID(),
                                slug: "safaridriver",
                                name: "Safari Driver",
                                command: "/usr/bin/safaridriver --mcp"
                            )
                        )
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func filterLogs(_ logs: [LogEntry]) -> [LogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return logs }
        return logs.filter { $0.message.localizedCaseInsensitiveContains(query) }
    }

    private func streamBadge(_ stream: LogEntry.Stream) -> String {
        switch stream {
        case .stdout: "OUT"
        case .stderr: "ERR"
        case .system: "SYS"
        }
    }

    private func streamColor(_ stream: LogEntry.Stream) -> Color {
        switch stream {
        case .stdout: .secondary
        case .stderr: .orange
        case .system: .blue
        }
    }

    private func statusBadge(_ status: ServerStatus) -> some View {
        Text(status.displayLabel)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(status.badgeColor.opacity(0.16), in: Capsule())
            .foregroundStyle(status.badgeColor)
    }
}
