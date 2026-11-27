import SwiftUI

/// SwiftUI leaf view presented inside an AppKit sheet for Bridge settings, Launch at Login, and Bearer token management.
struct SettingsView: View {
    @Environment(BridgeStore.self) private var bridgeStore
    @Environment(\.openURL) private var openURL

    let onClose: () -> Void

    @State private var portText = ""
    @State private var revealToken = false
    @State private var copiedToken = false
    @State private var copiedCurl = false
    @State private var confirmRegenerate = false

    private var parsedPort: Int? {
        guard let value = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)),
              (1024...65535).contains(value) else {
            return nil
        }
        return value
    }

    private var sampleCurlCommand: String {
        "curl -H \"Authorization: Bearer \(bridgeStore.bearerToken)\" \(BridgeURL.servers(port: bridgeStore.port))"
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
                    Picker(
                        "Show In",
                        selection: Binding(
                            get: { bridgeStore.presentationMode },
                            set: { bridgeStore.setPresentationMode($0) }
                        )
                    ) {
                        ForEach(AppPresentationMode.allCases, id: \.self) { mode in
                            Text(mode.displayLabel).tag(mode)
                        }
                    }

                    Toggle(
                        "Start on Launch",
                        isOn: Binding(
                            get: { bridgeStore.startOnLaunch },
                            set: { bridgeStore.setStartOnLaunch($0) }
                        )
                    )

                    LabeledContent("Login Item Status") {
                        Text(bridgeStore.launchAtLoginState.displayLabel)
                            .foregroundStyle(.secondary)
                    }

                    if let launchError = bridgeStore.launchAtLoginError {
                        Text(launchError)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                Section("Local HTTP Bridge") {
                    LabeledContent("Status") {
                        Text(bridgeStore.bridgeStatus.detailText)
                            .foregroundStyle(bridgeStore.bridgeStatus.indicatorColor)
                    }

                    HStack {
                        TextField("Port", text: $portText)
                            .font(.body.monospaced())
                            .frame(width: 110)
                        Button("Apply") {
                            if let parsedPort {
                                bridgeStore.updatePort(parsedPort)
                            }
                        }
                        .disabled(parsedPort == nil || parsedPort == bridgeStore.port)
                    }

                    LabeledContent("Discovery Endpoint") {
                        Text(BridgeURL.servers(port: bridgeStore.port))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }

                    LabeledContent("MCP Endpoint Pattern") {
                        Text(BridgeURL.endpoint(slug: "<slug>", port: bridgeStore.port))
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Authentication Token") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            Text(revealToken ? bridgeStore.bearerToken : String(repeating: "*", count: 32))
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
                                copyToPasteboard(bridgeStore.bearerToken)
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

                        if let keychainError = bridgeStore.keychainError {
                            Text(keychainError.displayMessage)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        } else {
                            Text("Stored in shared Keychain (\(bridgeStore.keychainAccessGroup))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        HStack {
                            Button {
                                copyToPasteboard(sampleCurlCommand)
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

                            Button("Regenerate Token", role: .destructive) {
                                confirmRegenerate = true
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                    }
                }

                Section {
                    HStack(spacing: 12) {
                        Image("WarpletLogo")
                            .resizable()
                            .interpolation(.high)
                            .frame(width: 38, height: 38)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Warplet")
                                .font(.headline)
                            Text("Connect ChatGPT, Claude, and Gemini to your local MCP servers.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Spacer(minLength: 8)

                        Button {
                            openURL(WarpletLinks.websiteURL)
                        } label: {
                            Label("Get Warplet", systemImage: "arrow.up.right")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 2)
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
        .frame(width: 520, height: 610)
        .onAppear {
            portText = String(bridgeStore.port)
        }
        .confirmationDialog(
            "Regenerate Bridge Token?",
            isPresented: $confirmRegenerate,
            titleVisibility: .visible
        ) {
            Button("Regenerate", role: .destructive) {
                bridgeStore.regenerateToken()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clients using the previous bearer token will receive 401 Unauthorized until updated.")
        }
    }
}
