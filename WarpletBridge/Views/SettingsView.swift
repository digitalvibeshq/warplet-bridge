import SwiftUI

/// SwiftUI leaf view presented inside an AppKit sheet for Bridge settings, Launch at Login, and Bearer token management.
struct SettingsView: View {
    let controller: BridgeAppController
    let onClose: () -> Void

    @State private var portText: String
    @State private var revealToken = false
    @State private var copiedToken = false
    @State private var copiedCurl = false
    @State private var confirmRegenerate = false

    init(controller: BridgeAppController, onClose: @escaping () -> Void) {
        self.controller = controller
        self.onClose = onClose
        _portText = State(initialValue: String(controller.settings.port))
    }

    private var parsedPort: Int? {
        guard let value = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1024...65535).contains(value) else {
            return nil
        }
        return value
    }

    private var sampleCurlCommand: String {
        "curl -H \"Authorization: Bearer \(controller.bearerToken)\" http://127.0.0.1:\(controller.settings.port)/servers"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings")
                .font(.headline)
                .padding(.horizontal, 20)
                .padding(.top, 18)
                .padding(.bottom, 12)

            Divider()

            Form {
                Section("General") {
                    Toggle(
                        "Start on Launch",
                        isOn: Binding(
                            get: { controller.startOnLaunch },
                            set: { controller.setStartOnLaunch($0) }
                        )
                    )

                    LabeledContent("Login Item Status") {
                        Text(LaunchAtLoginManager.statusDescription)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Local HTTP Bridge") {
                    LabeledContent("Status") {
                        Text(bridgeStatusText)
                            .foregroundStyle(bridgeStatusColor)
                    }

                    HStack {
                        TextField("Port", text: $portText)
                            .font(.body.monospaced())
                            .frame(width: 110)
                        Button("Apply") {
                            if let parsedPort {
                                controller.updatePort(parsedPort)
                            }
                        }
                        .disabled(parsedPort == nil || parsedPort == controller.settings.port)
                    }

                    LabeledContent("Discovery Endpoint") {
                        Text("http://127.0.0.1:\(controller.settings.port)/servers")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    LabeledContent("MCP Endpoint Pattern") {
                        Text("http://127.0.0.1:\(controller.settings.port)/mcp/<id>")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Authentication Token") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(revealToken ? controller.bearerToken : String(repeating: "*", count: 32))
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 6)
                                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))

                            Button {
                                revealToken.toggle()
                            } label: {
                                Image(systemName: revealToken ? "eye.slash" : "eye")
                            }
                            .buttonStyle(.bordered)
                            .help(revealToken ? "Hide Token" : "Reveal Token")

                            Button {
                                controller.copyToPasteboard(controller.bearerToken)
                                copiedToken = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedToken = false
                                }
                            } label: {
                                Label(copiedToken ? "Copied" : "Copy", systemImage: copiedToken ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.bordered)
                        }

                        HStack {
                            Text("Storage: \(controller.tokenStorageMode.rawValue)")
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            Spacer()

                            Button("Regenerate Token", role: .destructive) {
                                confirmRegenerate = true
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }

                        HStack {
                            Button {
                                controller.copyToPasteboard(sampleCurlCommand)
                                copiedCurl = true
                                Task {
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedCurl = false
                                }
                            } label: {
                                Label(copiedCurl ? "Copied curl Command" : "Copy curl Test Command", systemImage: copiedCurl ? "checkmark" : "terminal")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            Spacer()
                        }
                    }
                }

                if let error = controller.lastError {
                    Section {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            HStack {
                Spacer()
                Button("Done", action: onClose)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(width: 520, height: 470)
        .onAppear {
            controller.refreshLaunchAtLoginStatus()
        }
        .confirmationDialog(
            "Regenerate Bridge Token?",
            isPresented: $confirmRegenerate,
            titleVisibility: .visible
        ) {
            Button("Regenerate", role: .destructive) {
                controller.regenerateToken()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clients using the previous bearer token will receive 401 Unauthorized until updated.")
        }
    }

    private var bridgeStatusText: String {
        switch controller.bridgeStatus {
        case .listening(let port):
            "Listening on 127.0.0.1:\(port)"
        case .starting:
            "Starting..."
        case .failed(let message):
            "Failed: \(message)"
        case .stopped:
            "Stopped"
        }
    }

    private var bridgeStatusColor: Color {
        switch controller.bridgeStatus {
        case .listening: .green
        case .starting: .orange
        case .failed: .red
        case .stopped: .secondary
        }
    }
}
