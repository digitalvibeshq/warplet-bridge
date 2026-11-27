import SwiftUI

/// SwiftUI leaf view presented inside an AppKit sheet to import stdio MCP servers
/// discovered in Claude Desktop, Cursor, VS Code, and Claude Code configs.
struct ImportServersView: View {
    @Environment(ServersStore.self) private var serversStore

    let onDismiss: () -> Void

    @State private var discovered: [DiscoveredMCPServer] = []
    @State private var selectedIDs: Set<UUID> = []
    @State private var isLoading = true

    private var existingSlugs: Set<String> {
        Set(serversStore.servers.map(\.slug))
    }

    private var groupedBySource: [(source: MCPConfigSource, items: [DiscoveredMCPServer])] {
        MCPConfigSource.allCases.compactMap { source in
            let items = discovered.filter { $0.source == source }
            return items.isEmpty ? nil : (source, items)
        }
    }

    private var selectedServers: [ParsedMCPServer] {
        discovered.filter { selectedIDs.contains($0.id) }.map(\.server)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Import MCP Servers")
                    .font(.headline)
                Text("Select stdio servers from your existing MCP client configs.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 12)

            Divider()

            contentView

            Divider()

            HStack {
                if !discovered.isEmpty {
                    Button(selectedIDs.count == discovered.count ? "Deselect All" : "Select All") {
                        if selectedIDs.count == discovered.count {
                            selectedIDs.removeAll()
                        } else {
                            selectedIDs = Set(discovered.map(\.id))
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }

                Spacer()

                Button("Cancel", role: .cancel, action: onDismiss)
                    .keyboardShortcut(.cancelAction)

                Button(importButtonTitle) {
                    serversStore.importServers(selectedServers)
                    onDismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(selectedServers.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 420)
        .task {
            let found = await serversStore.discoverImportableServers()
            discovered = found
            // Pre-select servers that don't already match an existing slug or duplicate earlier selections.
            var seenSlugs = existingSlugs
            var initialSelection: Set<UUID> = []
            for item in found {
                let slug = item.server.slug
                if !seenSlugs.contains(slug) {
                    initialSelection.insert(item.id)
                    seenSlugs.insert(slug)
                }
            }
            selectedIDs = initialSelection
            isLoading = false
        }
    }

    private var importButtonTitle: String {
        let count = selectedServers.count
        if count == 0 {
            return "Import"
        }
        return count == 1 ? "Import 1 Server" : "Import \(count) Servers"
    }

    @ViewBuilder
    private var contentView: some View {
        if isLoading {
            VStack(spacing: 8) {
                ProgressView()
                Text("Scanning local MCP configs...")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if discovered.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(.system(size: 28))
                    .foregroundStyle(.secondary)
                Text("No stdio MCP servers found")
                    .font(.subheadline.weight(.medium))
                Text("Checked Claude Desktop, Cursor, VS Code, and Claude Code config files.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 36)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                ForEach(groupedBySource, id: \.source) { group in
                    Section {
                        ForEach(group.items) { item in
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
                                alreadyExists: existingSlugs.contains(item.server.slug)
                            )
                        }
                    } header: {
                        HStack {
                            Text(group.source.displayName)
                            Spacer()
                            Text(group.source.shortPath)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
            .listStyle(.inset)
        }
    }
}

private struct ImportServerRow: View {
    let item: DiscoveredMCPServer
    @Binding var isSelected: Bool
    let alreadyExists: Bool

    var body: some View {
        Toggle(isOn: $isSelected) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.server.name)
                        .font(.body.weight(.medium))
                    if alreadyExists {
                        Text("Already added")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.14), in: Capsule())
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
            }
        }
        .toggleStyle(.checkbox)
        .padding(.vertical, 2)
    }
}
