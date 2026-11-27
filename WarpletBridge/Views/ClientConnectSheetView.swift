import SwiftUI

/// Popover/sheet producing ready-to-paste HTTP MCP client configurations with URL and bearer token filled in.
struct ClientConnectSheetView: View {
    let server: MCPServerConfig
    let url: String
    let bearerToken: String

    @State private var selectedFormat: ClientConfigFormat = .claudeCode
    @State private var copied = false

    var body: some View {
        let snippet = selectedFormat.snippet(server: server, url: url, bearerToken: bearerToken)

        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connect a Client")
                        .font(.headline)
                    Text("Use \(server.name) over local Streamable HTTP from any MCP client.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Picker("Client", selection: $selectedFormat) {
                ForEach(ClientConfigFormat.allCases) { format in
                    Text(format.displayLabel).tag(format)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            Text(selectedFormat.instructionText)
                .font(.caption)
                .foregroundStyle(.secondary)

            ScrollView([.vertical, .horizontal]) {
                Text(snippet)
                    .font(.caption.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .frame(height: 150)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
            )

            HStack {
                Text("Includes your local bearer token.")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                Button {
                    copyToPasteboard(snippet)
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        copied = false
                    }
                } label: {
                    Label(copied ? "Copied" : "Copy Snippet", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 470)
    }
}
