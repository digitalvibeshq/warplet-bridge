import SwiftUI

/// Collapsible tool card displaying schema parameters and an inline interactive "Try it" playground.
struct ToolPlaygroundCardView: View {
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

            if !tool.properties.isEmpty && !isPlaygroundOpen {
                schemaSummaryList
            }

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
                                rawArgumentsText = buildArgumentsJSONString()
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

                if let result = callResult {
                    Toggle("Raw JSON", isOn: $showRawResult)
                        .toggleStyle(.checkbox)
                        .font(.caption2)

                    CopyActionButton(
                        title: "Copy",
                        controlSize: .mini,
                        valueProvider: { showRawResult ? result.rawJSON : result.textContent }
                    )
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

    private func buildArgumentsObject() -> [String: Any] {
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
                object[prop.name] = Int64(raw) ?? raw
            case .number:
                object[prop.name] = Double(raw) ?? raw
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
        return object
    }

    private func buildArgumentsJSONString() -> String {
        let object = buildArgumentsObject()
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
        let arguments: [String: Any]
        if useRawJSON {
            let trimmed = rawArgumentsText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                arguments = [:]
            } else if let data = trimmed.data(using: .utf8),
                      let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                arguments = parsed
            } else {
                callError = "Arguments must be a valid JSON object."
                return
            }
        } else {
            arguments = buildArgumentsObject()
        }

        isRunning = true
        callError = nil
        Task {
            let result = await serversStore.callTool(
                serverID: serverID,
                toolName: tool.name,
                argumentsJSON: arguments
            )
            callResult = result
            isRunning = false
        }
    }
}
