import AppKit
import SwiftUI

/// Read-only `NSTextView` log surface supporting native multi-line selection, copy, and incremental appends.
struct LogTextView: NSViewRepresentable {
    let logs: [LogEntry]
    let autoScroll: Bool

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)

    private static let hangingParagraphStyle: NSParagraphStyle = {
        let prefix = NSAttributedString(string: "00:00:00  SYS  ", attributes: [.font: monoFont])
        let style = NSMutableParagraphStyle()
        style.headIndent = ceil(prefix.size().width)
        style.lineSpacing = 2
        return style
    }()

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.isRichText = true
            textView.importsGraphics = false
            textView.allowsUndo = false
            textView.usesFindBar = true
            textView.isIncrementalSearchingEnabled = true
            textView.drawsBackground = true
            textView.backgroundColor = .textBackgroundColor
            textView.font = Self.monoFont
            textView.textContainerInset = NSSize(width: 12, height: 10)
            textView.isHorizontallyResizable = false
            textView.isVerticallyResizable = true
            textView.autoresizingMask = [.width]
            textView.textContainer?.widthTracksTextView = true
        }

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
              let storage = textView.textStorage else {
            return
        }

        let coordinator = context.coordinator
        let newIDs = logs.map(\.id)

        if newIDs == coordinator.renderedIDs {
            return
        }

        let isPureAppend = !coordinator.renderedIDs.isEmpty
            && newIDs.count > coordinator.renderedIDs.count
            && newIDs[coordinator.renderedIDs.count - 1] == coordinator.renderedIDs.last
            && newIDs.first == coordinator.renderedIDs.first

        if isPureAppend {
            let added = logs[coordinator.renderedIDs.count...]
            let chunk = Self.buildAttributedString(for: added, leadingNewline: true)
            storage.beginEditing()
            storage.append(chunk)
            storage.endEditing()
        } else {
            let full = Self.buildAttributedString(for: logs, leadingNewline: false)
            storage.beginEditing()
            storage.setAttributedString(full)
            storage.endEditing()
        }

        coordinator.renderedIDs = newIDs

        if autoScroll {
            textView.scrollToEndOfDocument(nil)
        }
    }

    private static func buildAttributedString<C: Collection>(
        for entries: C,
        leadingNewline: Bool
    ) -> NSAttributedString where C.Element == LogEntry {
        let result = NSMutableAttributedString()
        var needsNewline = leadingNewline

        for entry in entries {
            if needsNewline {
                result.append(NSAttributedString(string: "\n", attributes: [
                    .font: monoFont,
                    .paragraphStyle: hangingParagraphStyle,
                ]))
            }
            needsNewline = true

            let timestamp = timeFormatter.string(from: entry.timestamp)
            result.append(NSAttributedString(string: "\(timestamp)  ", attributes: [
                .font: monoFont,
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: hangingParagraphStyle,
            ]))

            let badge: String
            let badgeColor: NSColor
            let messageColor: NSColor
            switch entry.stream {
            case .stdout:
                badge = "OUT"
                badgeColor = .secondaryLabelColor
                messageColor = .labelColor
            case .stderr:
                badge = "ERR"
                badgeColor = .systemOrange
                messageColor = .systemOrange
            case .system:
                badge = "SYS"
                badgeColor = .systemBlue
                messageColor = .labelColor
            }

            result.append(NSAttributedString(string: "\(badge)  ", attributes: [
                .font: monoFont,
                .foregroundColor: badgeColor,
                .paragraphStyle: hangingParagraphStyle,
            ]))

            result.append(NSAttributedString(string: entry.message, attributes: [
                .font: monoFont,
                .foregroundColor: messageColor,
                .paragraphStyle: hangingParagraphStyle,
            ]))
        }

        return result
    }

    final class Coordinator {
        var renderedIDs: [UUID] = []
    }
}
