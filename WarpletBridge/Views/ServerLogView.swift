import SwiftUI

/// SwiftUI leaf view rendered inside the AppKit detail pane showing header controls,
/// Overview (Tools playground), live Traffic inspector, and raw process Logs.
struct ServerLogView: View {
    @Environment(ServersStore.self) private var serversStore
    @Environment(BridgeStore.self) private var bridgeStore

    let onAddServer: () -> Void
    let onImportServers: () -> Void
    let onEditServer: (MCPServerConfig) -> Void

    @State private var selectedTab: ServerDetailTab = .overview
    @State private var showDetails = false
    @State private var showConnectPopover = false
    @State private var searchText = ""
    @State private var autoScroll = true
    @State private var copiedEndpoint = false
    @State private var copiedLogs = false
    @State private var isHoveringStop = false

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
        let trafficCount = serversStore.traffic(for: server.id).count

        return VStack(spacing: 0) {
            serverHeader(server: server, status: status)
            Divider()
            tabBar(trafficCount: trafficCount)
            Divider()

            switch selectedTab {
            case .overview:
                ServerOverviewTabView(server: server)
            case .traffic:
                ServerTrafficTabView(server: server)
            case .logs:
                logsTabContent(for: server)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: server.id) { _, _ in
            showConnectPopover = false
            copiedEndpoint = false
            isHoveringStop = false
        }
    }

    // MARK: - Header

    private func serverHeader(server: MCPServerConfig, status: ServerStatus) -> some View {
        let sessions = serversStore.sessions(for: server.id)
        let connectedSummary = formatConnectedClients(sessions)
        let crashCount = serversStore.crashCount(for: server.id)
        let restartingAt = serversStore.restartingAt(for: server.id)
        let isStoppingOrActive = status.isActive || restartingAt != nil

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                HStack(spacing: 8) {
                    Text(server.name)
                        .font(.title3.weight(.semibold))
                        .lineLimit(1)

                    statusBadge(status, isRestarting: restartingAt != nil)

                    if crashCount > 0 {
                        Text("\(crashCount) \(crashCount == 1 ? "crash" : "crashes")")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.16), in: Capsule())
                            .foregroundStyle(.orange)
                    }

                    if let connectedSummary {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text(connectedSummary)
                                .font(.caption2.weight(.medium))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.12), in: Capsule())
                        .foregroundStyle(.green)
                    }
                }

                Spacer()

                HStack(spacing: 6) {
                    Button {
                        showConnectPopover.toggle()
                    } label: {
                        Label("Connect", systemImage: "link")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Connect Claude, Cursor, VS Code, or curl")
                    .popover(isPresented: $showConnectPopover, arrowEdge: .bottom) {
                        ClientConnectSheetView(
                            server: server,
                            url: server.endpointURL(port: bridgeStore.port),
                            bearerToken: bridgeStore.bearerToken
                        )
                    }

                    if isStoppingOrActive {
                        Button {
                            isHoveringStop = false
                            serversStore.toggleServer(id: server.id, bridgePort: bridgeStore.port)
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "stop.fill")
                                    .font(.system(size: 9))
                                Text("Stop")
                            }
                            .foregroundStyle(isHoveringStop ? .red : .primary)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .onHover { isHoveringStop = $0 }
                    } else {
                        Button {
                            serversStore.toggleServer(id: server.id, bridgePort: bridgeStore.port)
                        } label: {
                            Label("Start", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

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

            // Primary URL pill + uptime / status info + collapsible Details toggle
            HStack(spacing: 8) {
                let url = server.endpointURL(port: bridgeStore.port)
                Button {
                    copyToPasteboard(url)
                    copiedEndpoint = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copiedEndpoint = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(url)
                            .font(.caption.monospaced())
                            .lineLimit(1)
                        Image(systemName: copiedEndpoint ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                            .foregroundStyle(copiedEndpoint ? .green : .secondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .help("Click to copy endpoint URL")

                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        showDetails.toggle()
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: showDetails ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Details")
                            .font(.caption)
                    }
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)

                Spacer()

                headerTrailingStatus(status: status, restartingAt: restartingAt)
            }

            if showDetails {
                detailsPanel(server: server, status: status)
                    .transition(.opacity.combined(with: .move(edge: .top)))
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

    @ViewBuilder
    private func headerTrailingStatus(status: ServerStatus, restartingAt: Date?) -> some View {
        if let restartingAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remaining = max(1, Int(ceil(restartingAt.timeIntervalSince(context.date))))
                Text("Restarting in \(remaining)s")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        } else if case .failed(let reason) = status {
            Text(reason)
                .font(.caption)
                .foregroundStyle(.red)
                .lineLimit(1)
        } else if let startedAt = status.startedAt {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text("Up \(formatUptime(since: startedAt, now: context.date))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func detailsPanel(server: MCPServerConfig, status: ServerStatus) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            detailRow(label: "Command", value: server.commandLineDisplay, monospaced: true)
            if let cwd = server.workingDirectory, !cwd.isEmpty {
                detailRow(label: "Directory", value: cwd, monospaced: true)
            }
            if !server.environment.isEmpty {
                detailRow(
                    label: "Environment",
                    value: server.environment.keys.sorted().joined(separator: ", "),
                    monospaced: true
                )
            }
            if let pid = status.pid {
                detailRow(label: "Process", value: "PID \(pid)", monospaced: true)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
    }

    private func detailRow(label: String, value: String, monospaced: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(width: 78, alignment: .leading)
            Text(value)
                .font(monospaced ? .caption.monospaced() : .caption)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
    }

    // MARK: - Tab Bar

    private func tabBar(trafficCount: Int) -> some View {
        HStack(spacing: 4) {
            ForEach(ServerDetailTab.allCases) { tab in
                let isSelected = selectedTab == tab
                Button {
                    selectedTab = tab
                } label: {
                    HStack(spacing: 5) {
                        Text(tab.displayLabel)
                            .font(.caption.weight(isSelected ? .semibold : .regular))
                        if tab == .traffic && trafficCount > 0 {
                            Text("\(trafficCount)")
                                .font(.caption2.monospacedDigit())
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    (isSelected ? Color.accentColor : Color.secondary).opacity(0.18),
                                    in: Capsule()
                                )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        isSelected ? Color.accentColor.opacity(0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 6)
                    )
                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                }
                .buttonStyle(.plain)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    // MARK: - Logs Tab

    private func logsTabContent(for server: MCPServerConfig) -> some View {
        let allLogs = serversStore.logs(for: server.id)
        let filteredLogs = filterLogs(allLogs)

        return VStack(spacing: 0) {
            logToolbar(server: server, totalCount: allLogs.count, visibleCount: filteredLogs.count)
            Divider()
            logStreamView(logs: filteredLogs)
        }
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
        .background(.bar)
    }

    @ViewBuilder
    private func logStreamView(logs: [LogEntry]) -> some View {
        if logs.isEmpty {
            VStack(spacing: 6) {
                Text("No log output yet")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("Start the server to stream MCP process logs here.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
            .background(Color(nsColor: .textBackgroundColor))
        } else {
            LogTextView(logs: logs, autoScroll: autoScroll)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - First-Launch Empty State

    private var emptyState: some View {
        let discovered = serversStore.firstLaunchDiscovered
        let sourceSummary = formattedSourceList(from: discovered)

        return VStack(spacing: 14) {
            Image(systemName: "network")
                .font(.system(size: 38))
                .foregroundStyle(.secondary)
            Text("Warplet Bridge")
                .font(.title2.weight(.semibold))
            Text("Expose local stdio MCP servers (npx, uvx, or native binaries) over localhost Streamable HTTP.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 400)

            if serversStore.isScanningFirstLaunch {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Scanning Claude Desktop, Codex, Cursor, and Gemini...")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            } else if !discovered.isEmpty {
                VStack(spacing: 10) {
                    Text("Found \(discovered.count) \(discovered.count == 1 ? "server" : "servers") in \(sourceSummary)")
                        .font(.callout.weight(.medium))
                        .multilineTextAlignment(.center)

                    HStack(spacing: 10) {
                        Button("Import All (\(discovered.count))") {
                            let parsed = discovered.map { $0.server }
                            serversStore.importServers(
                                parsed,
                                startImmediately: true,
                                bridgePort: bridgeStore.port
                            )
                        }
                        .buttonStyle(.borderedProminent)

                        Button("Choose...", action: onImportServers)
                            .buttonStyle(.bordered)

                        Button("Add Manually", action: onAddServer)
                            .buttonStyle(.borderless)
                    }
                }
                .padding(16)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
                .padding(.top, 4)
            } else {
                HStack(spacing: 10) {
                    Button("Add MCP Server", action: onAddServer)
                        .buttonStyle(.borderedProminent)
                    Button("Import from Claude, Codex, Cursor...", action: onImportServers)
                        .buttonStyle(.bordered)
                }
                .padding(.top, 4)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
        .task {
            serversStore.scanForFirstLaunchIfNeeded()
        }
    }

    private func formattedSourceList(from discovered: [DiscoveredMCPServer]) -> String {
        var uniqueNames: [String] = []
        var seen: Set<String> = []
        for item in discovered {
            let name = item.source.displayName
            if seen.insert(name).inserted {
                uniqueNames.append(name)
            }
        }
        switch uniqueNames.count {
        case 0:
            return "installed MCP clients"
        case 1:
            return uniqueNames[0]
        case 2:
            return "\(uniqueNames[0]) and \(uniqueNames[1])"
        default:
            let allButLast = uniqueNames.dropLast().joined(separator: ", ")
            return "\(allButLast), and \(uniqueNames.last ?? "")"
        }
    }

    private func filterLogs(_ logs: [LogEntry]) -> [LogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return logs }
        return logs.filter { $0.message.localizedCaseInsensitiveContains(query) }
    }

    private func statusBadge(_ status: ServerStatus, isRestarting: Bool) -> some View {
        let label = isRestarting ? "Restarting..." : status.displayLabel
        let color: Color = isRestarting ? .orange : status.badgeColor
        return Text(label)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.16), in: Capsule())
            .foregroundStyle(color)
    }
}
