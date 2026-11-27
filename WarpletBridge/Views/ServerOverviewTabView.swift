import SwiftUI

/// Overview tab displaying introspected MCP tools, resources, prompts, and an interactive "Try it" tool playground.
struct ServerOverviewTabView: View {
    @Environment(ServersStore.self) private var serversStore
    @Environment(BridgeStore.self) private var bridgeStore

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
            // Toolbar
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                    TextField("Filter tools...", text: $searchText)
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
                .frame(maxWidth: 240)

                capabilitySummaryText(capabilities: capabilities, filteredToolCount: filteredTools.count)

                Spacer()

                if isInspecting {
                    ProgressView()
                        .controlSize(.small)
                }

                Button {
                    serversStore.inspectServer(id: server.id)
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
                                ToolCardView(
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
                    serversStore.startServer(id: server.id, bridgePort: bridgeStore.port)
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
                    serversStore.startServer(id: server.id, bridgePort: bridgeStore.port)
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
                serversStore.inspectServer(id: server.id)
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

// MARK: - Tool Card & Interactive Playground

private struct ToolCardView: View {
    @Environment(ServersStore.self) private var serversStore

    let serverID: UUID
    let tool: MCPToolInfo
    let isPlaygroundOpen: Bool
    let onTogglePlayground: () -> Void

    @State private var fieldValues: [String: String] = [:]
    @State private var boolValues: [String: Bool] = [:]
    @State private var useRawJSON = false
    @State private var rawArgumentsText = "{}"
    @State private var isRunning = false
    @State private var callResult: MCPToolCallResult?
    @State private var callError: String?
    @State private var showRawResult = false
    @State private var copiedResult = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tool.name)
                        .font(.system(.callout, design: .monospaced).weight(.semibold))
                        .textSelection(.enabled)

                    if let description = tool.description {
                        Text(description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                Spacer(minLength: 8)

                Button {
                    if !isPlaygroundOpen {
                        seedDefaultValuesIfNeeded()
                    }
                    onTogglePlayground()
                } label: {
                    Label(isPlaygroundOpen ? "Close" : "Try it", systemImage: isPlaygroundOpen ? "chevron.up" : "play.fill")
                        .font(.caption)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            // Readable schema parameters
            if !tool.properties.isEmpty && !isPlaygroundOpen {
                schemaSummaryList
            }

            // Inline interactive playground
            if isPlaygroundOpen {
                Divider()
                playgroundSection
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(
                    isPlaygroundOpen ? Color.accentColor.opacity(0.45) : Color.secondary.opacity(0.18),
                    lineWidth: 1
                )
        )
    }

    private var schemaSummaryList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(tool.properties) { prop in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(prop.name)
                        .font(.caption.monospaced().weight(.medium))
                    Text(prop.rawType)
                        .font(.caption2.monospaced())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 4))
                        .foregroundStyle(.secondary)
                    if prop.isRequired {
                        Text("required")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.orange)
                    }
                    if let desc = prop.description, !desc.isEmpty {
                        Text(desc)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .padding(.top, 2)
    }

    private var playgroundSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Arguments")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !tool.properties.isEmpty {
                    Toggle("Raw JSON", isOn: $useRawJSON)
                        .toggleStyle(.checkbox)
                        .font(.caption2)
                        .onChange(of: useRawJSON) { _, isRaw in
                            if isRaw {
                                rawArgumentsText = buildArgumentsJSON()
                            }
                        }
                }
            }

            if tool.properties.isEmpty {
                Text("This tool takes no arguments.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if useRawJSON {
                TextEditor(text: $rawArgumentsText)
                    .font(.caption.monospaced())
                    .frame(minHeight: 72, maxHeight: 140)
                    .padding(4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
                    )
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(tool.properties) { prop in
                        propertyInputRow(prop)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    runTool()
                } label: {
                    if isRunning {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Running...")
                        }
                    } else {
                        Label("Run Tool", systemImage: "play.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isRunning)

                if let result = callResult {
                    HStack(spacing: 6) {
                        Image(systemName: result.isError ? "xmark.circle.fill" : "checkmark.circle.fill")
                            .foregroundStyle(result.isError ? .red : .green)
                        Text("\(result.durationMs) ms")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                if callResult != nil {
                    Toggle("Raw JSON", isOn: $showRawResult)
                        .toggleStyle(.checkbox)
                        .font(.caption2)

                    Button {
                        if let result = callResult {
                            copyToPasteboard(showRawResult ? result.rawJSON : result.textContent)
                            copiedResult = true
                            Task {
                                try? await Task.sleep(for: .seconds(1.5))
                                copiedResult = false
                            }
                        }
                    } label: {
                        Label(copiedResult ? "Copied" : "Copy", systemImage: copiedResult ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.borderless)
                }
            }

            if let callError {
                Text(callError)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }

            if let result = callResult {
                ScrollView {
                    Text(showRawResult ? result.rawJSON : result.textContent)
                        .font(.caption.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(8)
                }
                .frame(minHeight: 44, maxHeight: 220)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color(nsColor: .textBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            result.isError ? Color.red.opacity(0.4) : Color.secondary.opacity(0.2),
                            lineWidth: 1
                        )
                )
            }
        }
    }

    @ViewBuilder
    private func propertyInputRow(_ prop: MCPToolSchemaProperty) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Text(prop.name)
                    .font(.caption.monospaced().weight(.medium))
                Text(prop.rawType)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                if prop.isRequired {
                    Text("required")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
            }

            if let enumValues = prop.enumValues, !enumValues.isEmpty {
                Picker(prop.name, selection: bindingForString(prop.name, defaultValue: prop.defaultValue ?? enumValues[0])) {
                    if !prop.isRequired {
                        Text("(none)").tag("")
                    }
                    ForEach(enumValues, id: \.self) { option in
                        Text(option).tag(option)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(maxWidth: 260, alignment: .leading)
            } else if prop.type == .boolean {
                Toggle(prop.description ?? prop.name, isOn: bindingForBool(prop.name))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .font(.caption)
            } else {
                TextField(
                    placeholder(for: prop),
                    text: bindingForString(prop.name, defaultValue: prop.defaultValue ?? "")
                )
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
                .controlSize(.small)
            }

            if prop.type != .boolean, let desc = prop.description, !desc.isEmpty {
                Text(desc)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func placeholder(for prop: MCPToolSchemaProperty) -> String {
        switch prop.type {
        case .array: "[...]"
        case .object: "{...}"
        case .integer: "0"
        case .number: "0.0"
        default: prop.defaultValue ?? prop.rawType
        }
    }

    private func bindingForString(_ key: String, defaultValue: String) -> Binding<String> {
        Binding(
            get: { fieldValues[key] ?? defaultValue },
            set: { fieldValues[key] = $0 }
        )
    }

    private func bindingForBool(_ key: String) -> Binding<Bool> {
        Binding(
            get: { boolValues[key] ?? false },
            set: { boolValues[key] = $0 }
        )
    }

    private func seedDefaultValuesIfNeeded() {
        for prop in tool.properties {
            if prop.type == .boolean {
                if boolValues[prop.name] == nil {
                    boolValues[prop.name] = (prop.defaultValue?.lowercased() == "true")
                }
            } else if fieldValues[prop.name] == nil {
                if let def = prop.defaultValue {
                    fieldValues[prop.name] = def
                } else if prop.isRequired, let firstEnum = prop.enumValues?.first {
                    fieldValues[prop.name] = firstEnum
                }
            }
        }
    }

    private func buildArgumentsJSON() -> String {
        var object: [String: Any] = [:]
        for prop in tool.properties {
            if prop.type == .boolean {
                if let val = boolValues[prop.name] {
                    if prop.isRequired || val {
                        object[prop.name] = val
                    }
                }
                continue
            }

            let raw = (fieldValues[prop.name] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                continue
            }

            switch prop.type {
            case .integer:
                if let intVal = Int64(raw) {
                    object[prop.name] = intVal
                } else {
                    object[prop.name] = raw
                }
            case .number:
                if let dblVal = Double(raw) {
                    object[prop.name] = dblVal
                } else {
                    object[prop.name] = raw
                }
            case .array, .object:
                if let data = raw.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) {
                    object[prop.name] = parsed
                } else {
                    object[prop.name] = raw
                }
            case .string, .boolean, .unknown:
                object[prop.name] = raw
            }
        }

        guard let data = try? JSONSerialization.data(
            withJSONObject: object,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ),
        let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private func runTool() {
        let argsJSON = useRawJSON ? rawArgumentsText : buildArgumentsJSON()
        isRunning = true
        callError = nil
        Task {
            do {
                let result = try await serversStore.callTool(
                    serverID: serverID,
                    toolName: tool.name,
                    argumentsJSON: argsJSON
                )
                callResult = result
            } catch {
                callError = error.localizedDescription
            }
            isRunning = false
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
