import SwiftUI

/// Overview tab displaying introspected MCP tools, resources, prompts, and the interactive tool playground.
struct ServerOverviewTabView: View {
    @Environment(ServersStore.self) private var serversStore

    let server: MCPServerConfig

    @State private var searchText = ""
    @State private var expandedToolName: String?

    var body: some View {
        let status = serversStore.status(for: server.id)
        let capabilities = serversStore.capabilities(for: server.id)
        let isInspecting = serversStore.isInspecting(serverID: server.id)

        VStack(spacing: 0) {
            if !status.isRunning {
                stoppedState(status: status)
            } else if isInspecting && capabilities == nil {
                loadingState
            } else if let capabilities {
                capabilitiesContent(capabilities: capabilities, isInspecting: isInspecting)
            } else {
                loadingState
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(nsColor: .textBackgroundColor))
        .onChange(of: server.id) { _, _ in
            searchText = ""
            expandedToolName = nil
        }
    }

    private func capabilitiesContent(
        capabilities: MCPServerCapabilitiesSnapshot,
        isInspecting: Bool
    ) -> some View {
        let filteredTools = filterTools(capabilities.tools)

        return VStack(spacing: 0) {
            HStack(spacing: 10) {
                FilterSearchField(
                    placeholder: "Filter tools...",
                    text: $searchText,
                    maxWidth: 240
                )

                capabilitySummaryText(capabilities: capabilities, filteredToolCount: filteredTools.count)

                Spacer()

                if isInspecting {
                    ProgressView()
                        .controlSize(.small)
                }

                Button {
                    serversStore.inspectCapabilities(for: server.id)
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
                .disabled(isInspecting)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)

            Divider()

            if let errorMessage = capabilities.errorMessage,
               capabilities.tools.isEmpty,
               capabilities.resources.isEmpty,
               capabilities.prompts.isEmpty {
                inspectionErrorView(errorMessage)
            } else if filteredTools.isEmpty && capabilities.resources.isEmpty && capabilities.prompts.isEmpty {
                emptyToolsView(hasSearch: !searchText.isEmpty)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        if !filteredTools.isEmpty {
                            sectionHeader(
                                title: "Tools",
                                count: filteredTools.count,
                                systemImage: "wrench.and.screwdriver"
                            )
                            ForEach(filteredTools) { tool in
                                ToolPlaygroundCardView(
                                    serverID: server.id,
                                    tool: tool,
                                    isPlaygroundOpen: expandedToolName == tool.name,
                                    onTogglePlayground: {
                                        withAnimation(.easeInOut(duration: 0.16)) {
                                            expandedToolName = expandedToolName == tool.name ? nil : tool.name
                                        }
                                    }
                                )
                            }
                        } else if !searchText.isEmpty {
                            Text("No tools match \"\(searchText)\".")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 8)
                        }

                        if !capabilities.resources.isEmpty && searchText.isEmpty {
                            sectionHeader(
                                title: "Resources",
                                count: capabilities.resources.count,
                                systemImage: "doc.text"
                            )
                            .padding(.top, 8)

                            ForEach(capabilities.resources) { resource in
                                ResourceCardView(resource: resource)
                            }
                        }

                        if !capabilities.prompts.isEmpty && searchText.isEmpty {
                            sectionHeader(
                                title: "Prompts",
                                count: capabilities.prompts.count,
                                systemImage: "text.bubble"
                            )
                            .padding(.top, 8)

                            ForEach(capabilities.prompts) { prompt in
                                PromptCardView(prompt: prompt)
                            }
                        }
                    }
                    .padding(14)
                }
            }
        }
    }

    private func capabilitySummaryText(
        capabilities: MCPServerCapabilitiesSnapshot,
        filteredToolCount: Int
    ) -> some View {
        var parts: [String] = []
        if searchText.isEmpty {
            parts.append("\(capabilities.tools.count) \(capabilities.tools.count == 1 ? "tool" : "tools")")
        } else {
            parts.append("\(filteredToolCount) of \(capabilities.tools.count) tools")
        }
        if !capabilities.resources.isEmpty {
            parts.append("\(capabilities.resources.count) \(capabilities.resources.count == 1 ? "resource" : "resources")")
        }
        if !capabilities.prompts.isEmpty {
            parts.append("\(capabilities.prompts.count) \(capabilities.prompts.count == 1 ? "prompt" : "prompts")")
        }
        return Text(parts.joined(separator: " · "))
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func sectionHeader(title: String, count: Int, systemImage: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(title)
                .font(.subheadline.weight(.semibold))
            Text("\(count)")
                .font(.caption2.weight(.medium))
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.secondary.opacity(0.14), in: Capsule())
                .foregroundStyle(.secondary)
        }
    }

    private func stoppedState(status: ServerStatus) -> some View {
        VStack(spacing: 10) {
            Image(systemName: status == .starting ? "bolt.horizontal.circle" : "power")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            if status == .starting {
                Text("Starting \(server.name)...")
                    .font(.callout.weight(.medium))
                ProgressView()
                    .controlSize(.small)
            } else if case .failed(let reason) = status {
                Text("\(server.name) stopped unexpectedly")
                    .font(.callout.weight(.medium))
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.red)
                Button("Start Server") {
                    serversStore.startServer(id: server.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 2)
            } else {
                Text("\(server.name) is not running")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(.secondary)
                Text("Start the server to inspect its MCP tools, resources, and prompts.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Button("Start Server") {
                    serversStore.startServer(id: server.id)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private var loadingState: some View {
        VStack(spacing: 10) {
            ProgressView()
                .controlSize(.regular)
            Text("Inspecting MCP capabilities...")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func inspectionErrorView(_ message: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 24))
                .foregroundStyle(.orange)
            Text("Could not inspect server capabilities")
                .font(.callout.weight(.medium))
            Text(message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button("Retry Inspection") {
                serversStore.inspectCapabilities(for: server.id)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func emptyToolsView(hasSearch: Bool) -> some View {
        VStack(spacing: 8) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            Text(hasSearch ? "No matching tools" : "No tools exposed")
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
            Text(hasSearch ? "Try a different filter term." : "This server did not advertise any tools, resources, or prompts.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    private func filterTools(_ tools: [MCPToolInfo]) -> [MCPToolInfo] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return tools }
        return tools.filter { tool in
            tool.name.localizedCaseInsensitiveContains(query)
                || (tool.description?.localizedCaseInsensitiveContains(query) ?? false)
        }
    }
}

// MARK: - Resource & Prompt Cards

private struct ResourceCardView: View {
    let resource: MCPResourceInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(resource.name)
                    .font(.callout.weight(.medium))
                if let mimeType = resource.mimeType {
                    Text(mimeType)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.secondary)
                }
            }
            Text(resource.uri)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let description = resource.description {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }
}

private struct PromptCardView: View {
    let prompt: MCPPromptInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(prompt.name)
                .font(.system(.callout, design: .monospaced).weight(.semibold))
            if let description = prompt.description {
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !prompt.arguments.isEmpty {
                HStack(spacing: 6) {
                    ForEach(prompt.arguments) { arg in
                        Text(arg.isRequired ? "\(arg.name)*" : arg.name)
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.18), lineWidth: 1)
        )
    }
}
