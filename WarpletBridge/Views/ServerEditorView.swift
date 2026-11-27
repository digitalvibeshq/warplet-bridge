import SwiftUI

/// SwiftUI leaf view presented inside an AppKit sheet to add or edit an MCP server configuration.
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

    @State private var name: String
    @State private var slug: String
    @State private var slugEditedManually: Bool
    @State private var command: String
    @State private var workingDirectory: String
    @State private var autoStart: Bool
    @State private var envRows: [EnvRow]

    init(existingServer: MCPServerConfig?, onDismiss: @escaping () -> Void) {
        self.existingServer = existingServer
        self.onDismiss = onDismiss

        _name = State(initialValue: existingServer?.name ?? "")
        _slug = State(initialValue: existingServer?.slug ?? "")
        _slugEditedManually = State(initialValue: existingServer != nil)
        _command = State(initialValue: existingServer?.command ?? "")
        _workingDirectory = State(initialValue: existingServer?.workingDirectory ?? "")
        _autoStart = State(initialValue: existingServer?.autoStart ?? false)

        let sortedEnv = (existingServer?.environment ?? [:])
            .sorted { $0.key < $1.key }
            .map { EnvRow(key: $0.key, value: $0.value) }
        _envRows = State(initialValue: sortedEnv)
    }

    private var normalizedSlug: String {
        MCPServerConfig.makeSlug(from: slug)
    }

    private var existingSlugs: Set<String> {
        Set(serversStore.servers.filter { $0.id != existingServer?.id }.map(\.slug))
    }

    private var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter a server name."
        }
        if normalizedSlug.isEmpty {
            return "Endpoint slug must contain a letter or number."
        }
        if existingSlugs.contains(normalizedSlug) {
            return "Endpoint slug '\(normalizedSlug)' is already in use."
        }
        if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "Enter the stdio command to launch."
        }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(existingServer == nil ? "Add MCP Server" : "Edit MCP Server")
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Divider()

            Form {
                Section("Server") {
                    TextField("Name", text: $name, prompt: Text("Safari Driver"))
                        .onChange(of: name) { _, newValue in
                            if !slugEditedManually {
                                slug = MCPServerConfig.makeSlug(from: newValue)
                            }
                        }

                    TextField("Endpoint Slug", text: $slug, prompt: Text("safaridriver"))
                        .font(.body.monospaced())
                        .onChange(of: slug) { _, newValue in
                            let derived = MCPServerConfig.makeSlug(from: name)
                            if newValue != derived {
                                slugEditedManually = true
                            }
                        }

                    LabeledContent("Exposed URL") {
                        Text(BridgeURL.endpoint(slug: normalizedSlug.isEmpty ? "<slug>" : normalizedSlug, port: bridgeStore.port))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }

                    TextField("Command", text: $command, prompt: Text("npx -y @modelcontextprotocol/server-everything"))
                        .font(.body.monospaced())

                    TextField("Working Directory (Optional)", text: $workingDirectory, prompt: Text("~/Projects"))
                        .font(.body.monospaced())

                    Toggle("Start automatically on launch", isOn: $autoStart)
                }

                Section {
                    if envRows.isEmpty {
                        Text("No custom environment variables")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($envRows) { $row in
                            HStack(spacing: 8) {
                                TextField("KEY", text: $row.key)
                                    .font(.body.monospaced())
                                    .frame(width: 150)
                                TextField("Value", text: $row.value)
                                    .font(.body.monospaced())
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

                    Button {
                        envRows.append(EnvRow(key: "", value: ""))
                    } label: {
                        Label("Add Environment Variable", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                } header: {
                    Text("Environment")
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                if let validationError {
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
        .frame(width: 520, height: 470)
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
        let config = MCPServerConfig(
            id: existingServer?.id ?? UUID(),
            slug: normalizedSlug,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            command: command.trimmingCharacters(in: .whitespacesAndNewlines),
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
