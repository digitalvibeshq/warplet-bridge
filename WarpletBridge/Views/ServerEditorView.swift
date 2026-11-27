import SwiftUI

/// SwiftUI leaf view presented inside an AppKit sheet to add or edit an MCP server configuration.
/// Accepts either a command line or a Claude Desktop / Cursor / VS Code JSON snippet in one field
/// and populates all editable fields below with what the parser detected.
struct ServerEditorView: View {
    struct EnvRow: Identifiable {
        let id = UUID()
        var key: String
        var value: String
    }

    @Environment(ServersStore.self) private var serversStore
    @Environment(BridgeStore.self) private var bridgeStore

    let existingServer: MCPServerConfig?
    let onDismiss: () -> Void

    @State private var rawInput: String
    @State private var parsedCandidates: [ParsedMCPServer] = []
    @State private var selectedCandidateIndex = 0
    @State private var command: String
    @State private var argumentsText: String
    @State private var executableLookup: ExecutableLookup?

    @State private var name: String
    @State private var nameEditedManually: Bool
    @State private var slug: String
    @State private var slugEditedManually: Bool
    @State private var workingDirectory: String
    @State private var autoStart: Bool
    @State private var envRows: [EnvRow]
    @State private var showAdvanced: Bool

    private let labelWidth: CGFloat = 82

    init(existingServer: MCPServerConfig?, onDismiss: @escaping () -> Void) {
        self.existingServer = existingServer
        self.onDismiss = onDismiss

        _rawInput = State(initialValue: "")
        _command = State(initialValue: existingServer?.command ?? "")
        _argumentsText = State(initialValue: MCPServerInputParser.formatArguments(existingServer?.args ?? []))
        _name = State(initialValue: existingServer?.name ?? "")
        _nameEditedManually = State(initialValue: existingServer != nil)
        _slug = State(initialValue: existingServer?.slug ?? "")
        _slugEditedManually = State(initialValue: existingServer != nil)
        _workingDirectory = State(initialValue: existingServer?.workingDirectory ?? "")
        _autoStart = State(initialValue: existingServer?.autoStart ?? true)

        let sortedEnv = (existingServer?.environment ?? [:])
            .sorted { $0.key < $1.key }
            .map { EnvRow(key: $0.key, value: $0.value) }
        _envRows = State(initialValue: sortedEnv)

        let hasAdvancedValues = existingServer != nil
            && (!(existingServer?.environment.isEmpty ?? true)
                || !(existingServer?.workingDirectory?.isEmpty ?? true)
                || existingServer?.autoStart == false)
        _showAdvanced = State(initialValue: hasAdvancedValues)
    }

    private var normalizedSlug: String {
        MCPServerConfig.makeSlug(from: slug)
    }

    private var existingSlugs: Set<String> {
        Set(serversStore.servers.filter { $0.id != existingServer?.id }.map(\.slug))
    }

    private var hasAnyInput: Bool {
        !rawInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var validationError: String? {
        if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a command or paste a config snippet."
        }
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a server name."
        }
        if normalizedSlug.isEmpty {
            return "Slug must contain a letter or number."
        }
        if existingSlugs.contains(normalizedSlug) {
            return "Slug '\(normalizedSlug)' is already in use."
        }
        return nil
    }

    private var advancedSummary: String {
        var parts: [String] = []
        let nonEmptyEnvCount = envRows.filter { !$0.key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
        if nonEmptyEnvCount > 0 {
            parts.append("\(nonEmptyEnvCount) env \(nonEmptyEnvCount == 1 ? "var" : "vars")")
        }
        if !workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            parts.append("working dir")
        }
        if !autoStart {
            parts.append("autostart off")
        }
        if parts.isEmpty {
            return "slug, working dir, env, autostart"
        }
        return parts.joined(separator: ", ")
    }

    private var preferredHeight: CGFloat {
        if existingServer == nil {
            return showAdvanced ? 600 : 455
        } else {
            return showAdvanced ? 490 : 340
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(existingServer == nil ? "Add MCP Server" : "Edit MCP Server")
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if existingServer == nil {
                        pasteInputSection
                    }
                    detectedFieldsSection
                    advancedSection
                }
                .padding(20)
            }

            Divider()

            footerBar
        }
        .frame(width: 540, height: preferredHeight)
        .animation(.easeInOut(duration: 0.16), value: showAdvanced)
        .task(id: command) {
            let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                executableLookup = nil
                return
            }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            executableLookup = await serversStore.resolveExecutable(trimmed)
        }
    }

    private var pasteInputSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Command or config")
                .font(.subheadline.weight(.medium))

            ZStack(alignment: .topLeading) {
                if rawInput.isEmpty {
                    Text("Paste a command line or Claude Desktop / Cursor JSON snippet")
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .allowsHitTesting(false)
                }

                TextEditor(text: $rawInput)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 4)
                    .onChange(of: rawInput) { _, newValue in
                        handleInputChanged(newValue)
                    }
            }
            .frame(minHeight: 74, maxHeight: 110)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color.secondary.opacity(0.28), lineWidth: 1)
            )

            if parsedCandidates.count > 1 {
                HStack(spacing: 8) {
                    Text("Server from JSON")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Picker("", selection: $selectedCandidateIndex) {
                        ForEach(Array(parsedCandidates.enumerated()), id: \.offset) { index, candidate in
                            Text(candidate.name).tag(index)
                        }
                    }
                    .labelsHidden()
                    .controlSize(.small)
                    .onChange(of: selectedCandidateIndex) { _, newIndex in
                        guard parsedCandidates.indices.contains(newIndex) else { return }
                        applyParsedServer(parsedCandidates[newIndex], replaceEnvAndCwd: true)
                    }
                    Spacer()
                }
            }
        }
    }

    private var nameBinding: Binding<String> {
        Binding(
            get: { name },
            set: { newValue in
                name = newValue
                nameEditedManually = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                if !slugEditedManually {
                    slug = newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? ""
                        : serversStore.uniqueSlug(for: newValue, excluding: existingServer?.id)
                }
            }
        )
    }

    private var slugBinding: Binding<String> {
        Binding(
            get: { slug },
            set: { newValue in
                slug = newValue
                slugEditedManually = !newValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        )
    }

    private var detectedFieldsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Text("Name")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: labelWidth, alignment: .trailing)

                TextField("Server name", text: nameBinding)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .center, spacing: 12) {
                    Text("Command")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .trailing)

                    TextField("Executable or path", text: $command)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                }

                if let lookup = executableLookup {
                    HStack(spacing: 5) {
                        Image(systemName: lookup.isFound ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(lookup.isFound ? Color.green : Color.orange)
                            .font(.caption)
                        Text(lookup.statusMessage)
                            .font(.caption)
                            .foregroundStyle(lookup.isFound ? Color.secondary : Color.orange)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.leading, labelWidth + 12)
                }
            }

            HStack(alignment: .center, spacing: 12) {
                Text("Arguments")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(width: labelWidth, alignment: .trailing)

                TextField("Optional arguments", text: $argumentsText)
                    .textFieldStyle(.roundedBorder)
                    .font(.body.monospaced())
            }

            if !normalizedSlug.isEmpty {
                HStack(alignment: .center, spacing: 12) {
                    Text("URL")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .trailing)

                    Text(BridgeURL.endpoint(slug: normalizedSlug, port: bridgeStore.port))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
    }

    private var advancedSection: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .center, spacing: 12) {
                    Text("Slug")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .trailing)
                    TextField("endpoint-slug", text: slugBinding)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                }

                HStack(alignment: .center, spacing: 12) {
                    Text("Working Dir")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(width: labelWidth, alignment: .trailing)
                    TextField("Optional path", text: $workingDirectory)
                        .textFieldStyle(.roundedBorder)
                        .font(.body.monospaced())
                }

                HStack(alignment: .center, spacing: 12) {
                    Color.clear
                        .frame(width: labelWidth, height: 1)
                    Toggle("Start automatically on launch", isOn: $autoStart)
                        .font(.subheadline)
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Environment")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button {
                            envRows.append(EnvRow(key: "", value: ""))
                        } label: {
                            Label("Add Variable", systemImage: "plus")
                                .font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }

                    if envRows.isEmpty {
                        Text("No custom environment variables")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach($envRows) { $row in
                            HStack(spacing: 8) {
                                TextField("KEY", text: $row.key)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption.monospaced())
                                    .frame(width: 150)
                                TextField("Value", text: $row.value)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.caption.monospaced())
                                Button {
                                    envRows.removeAll { $0.id == row.id }
                                } label: {
                                    Image(systemName: "minus.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                }
                .padding(.top, 4)
            }
            .padding(.top, 10)
        } label: {
            HStack(spacing: 6) {
                Text("Advanced")
                    .font(.subheadline.weight(.medium))
                Text("(\(advancedSummary))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var footerBar: some View {
        HStack {
            if let validationError, hasAnyInput {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel", role: .cancel, action: onDismiss)
                .keyboardShortcut(.cancelAction)
            Button(existingServer == nil ? "Add" : "Save") {
                save()
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(validationError != nil)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    private func handleInputChanged(_ newValue: String) {
        let parsed = MCPServerInputParser.parse(newValue)
        parsedCandidates = parsed
        selectedCandidateIndex = 0

        guard let first = parsed.first else {
            command = ""
            argumentsText = ""
            executableLookup = nil
            if !nameEditedManually {
                name = ""
            }
            if !slugEditedManually {
                slug = nameEditedManually
                    ? serversStore.uniqueSlug(for: name, excluding: existingServer?.id)
                    : ""
            }
            return
        }

        let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let isJSONPaste = trimmed.hasPrefix("{") || trimmed.hasPrefix("\"")
        applyParsedServer(first, replaceEnvAndCwd: isJSONPaste)
    }

    private func applyParsedServer(_ parsed: ParsedMCPServer, replaceEnvAndCwd: Bool) {
        command = parsed.command
        argumentsText = MCPServerInputParser.formatArguments(parsed.args)

        if !nameEditedManually {
            name = parsed.name
        }
        if !slugEditedManually {
            let candidate = nameEditedManually ? name : (parsed.slug.isEmpty ? parsed.name : parsed.slug)
            slug = candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? ""
                : serversStore.uniqueSlug(for: candidate, excluding: existingServer?.id)
        }

        if replaceEnvAndCwd || !parsed.environment.isEmpty {
            envRows = parsed.environment
                .sorted { $0.key < $1.key }
                .map { EnvRow(key: $0.key, value: $0.value) }
        }

        if let cwd = parsed.workingDirectory {
            workingDirectory = cwd
        } else if replaceEnvAndCwd {
            workingDirectory = ""
        }

        if !parsed.environment.isEmpty || parsed.workingDirectory != nil {
            showAdvanced = true
        }
    }

    private func save() {
        var envDict: [String: String] = [:]
        for row in envRows {
            let key = row.key.trimmingCharacters(in: .whitespacesAndNewlines)
            if !key.isEmpty {
                envDict[key] = row.value
            }
        }
        let cwd = workingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        let args = MCPServerInputParser.tokenizeCommandLine(argumentsText)
        let config = MCPServerConfig(
            id: existingServer?.id ?? UUID(),
            slug: normalizedSlug,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            command: command.trimmingCharacters(in: .whitespacesAndNewlines),
            args: args,
            environment: envDict,
            workingDirectory: cwd.isEmpty ? nil : cwd,
            autoStart: autoStart
        )

        if existingServer != nil {
            serversStore.updateServer(config, bridgePort: bridgeStore.port)
        } else {
            serversStore.addServer(config)
        }
        onDismiss()
    }
}
