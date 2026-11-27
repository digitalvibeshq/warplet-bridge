import SwiftUI

/// Shared formatters for SwiftUI views (avoids duplicating `DateFormatter` across view files).
@MainActor
enum ViewFormatters {
    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()
}

/// Reusable rounded filter search input with clear button, shared across Overview, Traffic, and Logs.
struct FilterSearchField: View {
    let placeholder: String
    @Binding var text: String
    var maxWidth: CGFloat? = 220

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .font(.caption)

            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .font(.subheadline)

            if !text.isEmpty {
                Button {
                    text = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 6))
        .frame(maxWidth: maxWidth)
    }
}

/// Reusable copy-to-pasteboard button with transient checkmark confirmation feedback.
struct CopyActionButton: View {
    let title: String
    var copiedTitle: String = "Copied"
    var icon: String = "doc.on.doc"
    var controlSize: ControlSize = .small
    var prominent: Bool = false
    let valueProvider: () -> String

    @State private var didCopy = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Group {
            if prominent {
                buttonContent
                    .buttonStyle(.borderedProminent)
            } else {
                buttonContent
                    .buttonStyle(.bordered)
            }
        }
        .controlSize(controlSize)
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }

    private var buttonContent: some View {
        Button {
            copyToPasteboard(valueProvider())
            didCopy = true
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                didCopy = false
            }
        } label: {
            Label(didCopy ? copiedTitle : title, systemImage: didCopy ? "checkmark" : icon)
                .foregroundStyle(didCopy && !prominent ? Color.green : Color.primary)
        }
    }
}

/// Compact icon-only copy button with transient checkmark confirmation.
struct CopyIconButton: View {
    let helpText: String
    let valueProvider: () -> String

    @State private var didCopy = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            copyToPasteboard(valueProvider())
            didCopy = true
            resetTask?.cancel()
            resetTask = Task {
                try? await Task.sleep(for: .seconds(1.4))
                guard !Task.isCancelled else { return }
                didCopy = false
            }
        } label: {
            Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                .font(.caption)
                .foregroundStyle(didCopy ? Color.green : Color.secondary)
        }
        .buttonStyle(.plain)
        .help(helpText)
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
}
