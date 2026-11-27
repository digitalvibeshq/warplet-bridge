import SwiftUI

/// Live JSON-RPC traffic feed for a single MCP server with expandable request and response payloads.
struct ServerTrafficTabView: View {
    @Environment(ServersStore.self) private var serversStore

    let server: MCPServerConfig

    @State private var searchText = ""
    @State private var selectedEventID: UUID?

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    var body: some View {
        let events = serversStore.traffic(for: server.id)
        let filtered = filterEvents(events)

        VStack(spacing: 0) {
            toolbar(totalCount: events.count, visibleCount: filtered.count)
            Divider()

            if filtered.isEmpty {
                emptyState(hasEvents: !events.isEmpty)
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(filtered) { event in
                            TrafficEventRowView(
                                event: event,
                                timeString: Self.timeFormatter.string(from: event.timestamp),
                                isExpanded: selectedEventID == event.id,
                                onToggle: {
                                    withAnimation(.easeInOut(duration: 0.14)) {
                                        selectedEventID = selectedEventID == event.id ? nil : event.id
                                    }
                                }
                            )
                            Divider()
                        }
                    }
                }
                .background(Color(nsColor: .textBackgroundColor))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onChange(of: server.id) { _, _ in
            searchText = ""
            selectedEventID = nil
        }
    }

    private func toolbar(totalCount: Int, visibleCount: Int) -> some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .font(.caption)
                TextField("Filter by tool, method, or client...", text: $searchText)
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

            Text(
                searchText.isEmpty
                    ? "\(totalCount) \(totalCount == 1 ? "call" : "calls")"
                    : "\(visibleCount) of \(totalCount) calls"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            Spacer()

            Button {
                serversStore.clearTraffic(for: server.id)
                selectedEventID = nil
            } label: {
                Label("Clear", systemImage: "trash")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(totalCount == 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func emptyState(hasEvents: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 26))
                .foregroundStyle(.secondary)
            Text(hasEvents ? "No matching calls" : "No MCP traffic yet")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(
                hasEvents
                    ? "Try a different filter."
                    : "JSON-RPC calls from Warplet, connected clients, or the Overview playground appear here in real time."
            )
            .font(.caption)
            .foregroundStyle(.tertiary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func filterEvents(_ events: [MCPTrafficEvent]) -> [MCPTrafficEvent] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return events }
        return events.filter { event in
            event.method.localizedCaseInsensitiveContains(query)
                || event.clientName.localizedCaseInsensitiveContains(query)
                || (event.toolName?.localizedCaseInsensitiveContains(query) ?? false)
                || (event.argumentsSummary?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }
}

private struct TrafficEventRowView: View {
    let event: MCPTrafficEvent
    let timeString: String
    let isExpanded: Bool
    let onToggle: () -> Void

    @State private var copiedRequest = false
    @State private var copiedResponse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .frame(width: 10)

                    Text(timeString)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)

                    Text(event.clientName)
                        .font(.caption2.weight(.medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(clientBadgeColor.opacity(0.14), in: Capsule())
                        .foregroundStyle(clientBadgeColor)

                    Image(systemName: "arrow.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)

                    Text(event.toolName ?? event.method)
                        .font(.caption.monospaced().weight(.semibold))
                        .lineLimit(1)

                    if let summary = event.argumentsSummary {
                        Text(summary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    Text("\(event.statusCode)")
                        .font(.caption2.monospaced().weight(.semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            (event.isError ? Color.red : Color.green).opacity(0.15),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                        .foregroundStyle(event.isError ? .red : .green)

                    Text("\(event.durationMs) ms")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 46, alignment: .trailing)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .background(isExpanded ? Color.accentColor.opacity(0.06) : Color.clear)

            if isExpanded {
                VStack(alignment: .leading, spacing: 10) {
                    if let errorMessage = event.errorMessage {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }

                    payloadSection(
                        title: "Request (\(event.method))",
                        json: event.requestJSON,
                        copied: $copiedRequest
                    )

                    if let responseJSON = event.responseJSON {
                        payloadSection(
                            title: "Response",
                            json: responseJSON,
                            copied: $copiedResponse
                        )
                    }
                }
                .padding(.horizontal, 32)
                .padding(.top, 6)
                .padding(.bottom, 12)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
            }
        }
    }

    private var clientBadgeColor: Color {
        if event.clientName == "Playground" {
            return .purple
        }
        return .blue
    }

    private func payloadSection(title: String, json: String, copied: Binding<Bool>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    copyToPasteboard(json)
                    copied.wrappedValue = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied.wrappedValue = false
                    }
                } label: {
                    Label(copied.wrappedValue ? "Copied" : "Copy", systemImage: copied.wrappedValue ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.borderless)
            }

            ScrollView {
                Text(json)
                    .font(.caption2.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .frame(minHeight: 40, maxHeight: 180)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
            )
        }
    }
}
