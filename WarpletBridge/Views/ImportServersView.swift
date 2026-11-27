import SwiftUI

/// SwiftUI leaf view presented inside an AppKit sheet to scan and import stdio MCP servers
/// discovered in local configs (Claude Desktop, Cursor, VS Code, Claude Code, Gemini/Antigravity, Codex).
struct ImportServersView: View {
    private struct ConfigGroup: Identifiable {
        let source: MCPConfigSource
        let configPath: String
        let items: [DiscoveredMCPServer]

        var id: String { "\(source.rawValue):\(configPath)" }
    }

    @Environment(ServersStore.self) private var serversStore
    @Environment(BridgeStore.self) private var bridgeStore

    let onDismiss: () -> Void

    @State private var discovered: [DiscoveredMCPServer] = []
    @State private var selectedIDs: Set<UUID> = []
    @State private var isLoading = true
    @State private var startImmediately = false
    @State private var scanToken = UUID()

    private var groupedByConfig: [ConfigGroup] {
        var groups: [ConfigGroup] = []
        for source in MCPConfigSource.allCases {
            let sourceItems = discovered.filter { $0.source == source }
            guard !sourceItems.isEmpty else { continue }
            var pathsInOrder: [String] = []
            for item in sourceItems where !pathsInOrder.contains(item.configPath) {
                pathsInOrder.append(item.configPath)
            }
            for path in pathsInOrder {
                let items = sourceItems.filter { $0.configPath == path }
                groups.append(ConfigGroup(source: source, configPath: path, items: items))
            }
        }
        return groups
    }

    private var selectedServers: [ParsedMCPServer] {
        discovered.filter { selectedIDs.contains($0.id) }.map(\.server)
    }

    private var alreadyImportedCount: Int {
        discovered.filter { serversStore.matchingExistingServer(for: $0.server) != nil }.count
    }

    private var newItemIDs: Set<UUID> {
        var seenSignatures: Set<String> = []
        var ids: Set<UUID> = []
        for item in discovered {
            guard serversStore.matchingExistingServer(for: item.server) == nil else {
                continue
            }
            let signature = item.server.slug + "\0" + item.server.commandLineDisplay
            if seenSignatures.insert(signature).inserted {
                ids.insert(item.id)
            }
        }
        return ids
    }

    private var allNewSelected: Bool {
        let candidates = newItemIDs
        return !candidates.isEmpty && candidates.isSubset(of: selectedIDs)
    }

    private var headerSubtitle: String {
        if isLoading {
            return "Scanning local MCP client configs..."
        }
        if discovered.isEmpty {
            return "No stdio MCP servers found in local configs."
        }
        let configCount = groupedByConfig.count
        let serverLabel = discovered.count == 1 ? "1 server" : "\(discovered.count) servers"
        let configLabel = configCount == 1 ? "1 config" : "\(configCount) configs"
        if alreadyImportedCount > 0 {
            return "Found \(serverLabel) across \(configLabel) (\(alreadyImportedCount) already imported)."
        }
        return "Found \(serverLabel) across \(configLabel)."
    }

    private var checkedSourcesSummary: String {
        let names = MCPConfigSource.allCases.map(\.displayName)
        guard names.count > 1 else { return names.first ?? "" }
        let leading = names.dropLast().joined(separator: ", ")
        return "Checked \(leading), and \(names.last!) config files."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Import MCP Servers")
                        .font(.headline)
                    Text(headerSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    scanToken = UUID()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            contentView

            Divider()

            footerBar
        }
        .frame(minWidth: 500, idealWidth: 580, minHeight: 360, idealHeight: 460)
        .task(id: scanToken) {
            await performScan()
        }
    }

    private var importButtonTitle: String {
        let count = selectedServers.count
        if count == 0 {
            return "Import"
        }
        return count == 1 ? "Import 1 Server" : "Import \(count) Servers"
    }

    private var footerBar: some View {
        HStack(spacing: 12) {
            if !isLoading && !discovered.isEmpty {
                if !newItemIDs.isEmpty {
                    Button(allNewSelected ? "Deselect All" : "Select All New") {
                        if allNewSelected {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = newItemIDs
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }

                Toggle("Start after import", isOn: $startImmediately)
                    .font(.caption)
                    .toggleStyle(.checkbox)
            }

            Spacer()

            Button("Cancel", role: .cancel, action: onDismiss)
                .keyboardShortcut(.cancelAction)

            Button(importButtonTitle) {
                serversStore.importServers(
                    selectedServers,
                    startImmediately: startImmediately,
                    bridgePort: bridgeStore.port
                )
                onDismiss()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(isLoading || selectedServers.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var contentView: some View {
        if isLoading {
            VStack(spacing: 10) {
                ProgressView()
                Text("Scanning local MCP configs...")
                    .font(.subheadline.weight(.medium))
                Text(checkedSourcesSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if discovered.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text("No stdio MCP servers found")
                    .font(.subheadline.weight(.medium))
                Text(checkedSourcesSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(groupedByConfig) { group in
                    Section {
                        ForEach(group.items) { item in
                            let existingMatch = serversStore.matchingExistingServer(for: item.server)
                            ImportServerRow(
                                item: item,
                                isSelected: Binding(
                                    get: { selectedIDs.contains(item.id) },
                                    set: { isOn in
                                        if isOn {
                                            selectedIDs.insert(item.id)
                                        } else {
                                            selectedIDs.remove(item.id)
                                        }
                                    }
                                ),
                                existingMatch: existingMatch
                            )
                        }
                    } header: {
                        HStack(spacing: 8) {
                            Text(group.source.displayName)
                                .font(.caption.weight(.semibold))
                            Spacer()
                            Text(group.configPath)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }

    private func performScan() async {
        isLoading = true
        let found = await serversStore.discoverImportableServers()
        guard !Task.isCancelled else { return }
        discovered = found
        selectedIDs = newItemIDs
        isLoading = false
    }
}

private struct ImportServerRow: View {
    let item: DiscoveredMCPServer
    @Binding var isSelected: Bool
    let existingMatch: MCPServerConfig?

    var body: some View {
        Toggle(isOn: $isSelected) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.server.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(existingMatch == nil ? .primary : .secondary)

                    if let existingMatch {
                        let label = existingMatch.name.caseInsensitiveCompare(item.server.name) == .orderedSame
                            ? "Already imported"
                            : "Already imported as \(existingMatch.name)"
                        Text(label)
                            .font(.caption2)
                            .foregroundStyle(.green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.14), in: Capsule())
                    }

                    if !item.server.environment.isEmpty {
                        let count = item.server.environment.count
                        Text("\(count) env \(count == 1 ? "var" : "vars")")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.12), in: Capsule())
                    }
                }

                Text(item.server.commandLineDisplay)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                if let cwd = item.server.workingDirectory, !cwd.isEmpty {
                    Text("Working dir: \(cwd)")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 3)
    }
}
