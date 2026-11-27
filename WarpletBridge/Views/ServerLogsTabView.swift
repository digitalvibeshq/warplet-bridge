import SwiftUI

/// Logs tab view with filter toolbar, auto-scroll toggle, copy/clear actions, and incremental `LogTextView`.
struct ServerLogsTabView: View {
    @Environment(ServersStore.self) private var serversStore

    let server: MCPServerConfig

    @State private var searchText = ""
    @State private var autoScroll = true

    var body: some View {
        let allLogs = serversStore.logs(for: server.id)
        let filteredLogs = filterLogs(allLogs)

        VStack(spacing: 0) {
            logToolbar(totalCount: allLogs.count, visibleCount: filteredLogs.count)
            Divider()
            logStreamView(logs: filteredLogs)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: server.id) { _, _ in
            searchText = ""
        }
    }

    private func logToolbar(totalCount: Int, visibleCount: Int) -> some View {
        HStack(spacing: 10) {
            FilterSearchField(
                placeholder: "Filter logs...",
                text: $searchText,
                maxWidth: 260
            )

            Text(searchText.isEmpty ? "\(totalCount) lines" : "\(visibleCount) of \(totalCount) lines")
                .font(.caption)
                .foregroundStyle(.secondary)

            Spacer()

            Toggle("Auto-scroll", isOn: $autoScroll)
                .toggleStyle(.checkbox)
                .font(.caption)

            CopyActionButton(
                title: "Copy",
                controlSize: .mini,
                valueProvider: {
                    serversStore.logs(for: server.id)
                        .map { "[\(ViewFormatters.timeFormatter.string(from: $0.timestamp))] [\($0.stream.rawValue.uppercased())] \($0.message)" }
                        .joined(separator: "\n")
                }
            )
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

    private func filterLogs(_ logs: [LogEntry]) -> [LogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return logs }
        return logs.filter { $0.message.localizedCaseInsensitiveContains(query) }
    }
}
