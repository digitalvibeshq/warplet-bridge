import AppKit
import SwiftUI

/// AppKit `NSTextView`-backed log viewer with O(new lines) sliding-window updates even at the 2000-line cap,
/// multi-line text selection, Cmd+C copy, and Cmd+F find bar support.
struct LogTextView: NSViewRepresentable {
    let logs: [LogEntry]
    let autoScroll: Bool

    private static let monoFont = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
    private static let badgeFont = NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold)
    private static let hangingParagraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byWordWrapping
        style.lineSpacing = 2
        let prefixWidth = ("00:00:00  SYS  " as NSString).size(withAttributes: [.font: monoFont]).width
        style.headIndent = ceil(prefixWidth)
        return style
    }()

    final class Coordinator {
        var renderedIDs: [UUID] = []
        /// Exact UTF-16 length of each rendered entry (excluding the `\n` separator between entries).
        var entryUTF16Lengths: [Int] = []
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor

        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.isRichText = true
            textView.importsGraphics = false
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

        // Fast-path: identical boundaries & count.
        if logs.count == coordinator.renderedIDs.count,
           logs.first?.id == coordinator.renderedIDs.first,
           logs.last?.id == coordinator.renderedIDs.last {
            return
        }

        if logs.isEmpty {
            if storage.length > 0 {
                storage.beginEditing()
                storage.setAttributedString(NSAttributedString())
                storage.endEditing()
            }
            coordinator.renderedIDs.removeAll(keepingCapacity: true)
            coordinator.entryUTF16Lengths.removeAll(keepingCapacity: true)
            return
        }

        // Sliding-window incremental update: handles both pure appends (trimCount == 0)
        // AND capped rolling buffers where the oldest N lines were trimmed and M new lines appended.
        if !coordinator.renderedIDs.isEmpty,
           let firstNewID = logs.first?.id,
           let trimCount = coordinator.renderedIDs.firstIndex(of: firstNewID) {
            let overlapCount = coordinator.renderedIDs.count - trimCount
            if overlapCount > 0,
               overlapCount <= logs.count,
               coordinator.renderedIDs.last == logs[overlapCount - 1].id {
                storage.beginEditing()

                if trimCount > 0 {
                    // Each trimmed entry was followed by a single "\n" separator (overlapCount > 0 guarantees it).
                    let deleteChars = coordinator.entryUTF16Lengths[0..<trimCount].reduce(0, +) + trimCount
                    let clampedDelete = min(deleteChars, storage.length)
                    if clampedDelete > 0 {
                        storage.deleteCharacters(in: NSRange(location: 0, length: clampedDelete))
                    }
                    coordinator.renderedIDs.removeFirst(trimCount)
                    coordinator.entryUTF16Lengths.removeFirst(trimCount)
                }

                if overlapCount < logs.count {
                    let added = logs[overlapCount...]
                    let (chunk, addedLengths) = Self.buildAttributedString(
                        for: added,
                        leadingNewline: !coordinator.renderedIDs.isEmpty
                    )
                    storage.append(chunk)
                    coordinator.renderedIDs.append(contentsOf: added.map(\.id))
                    coordinator.entryUTF16Lengths.append(contentsOf: addedLengths)
                }

                storage.endEditing()

                if autoScroll {
                    textView.scrollToEndOfDocument(nil)
                }
                return
            }
        }

        // Full rebuild fallback (server switched, filter changed, or cleared).
        let (full, lengths) = Self.buildAttributedString(for: logs, leadingNewline: false)
        storage.beginEditing()
        storage.setAttributedString(full)
        storage.endEditing()

        coordinator.renderedIDs = logs.map(\.id)
        coordinator.entryUTF16Lengths = lengths

        if autoScroll {
            textView.scrollToEndOfDocument(nil)
        }
    }

    private static func buildAttributedString<C: Collection>(
        for entries: C,
        leadingNewline: Bool
    ) -> (NSAttributedString, [Int]) where C.Element == LogEntry {
        let result = NSMutableAttributedString()
        var lengths: [Int] = []
        lengths.reserveCapacity(entries.count)
        var needsNewline = leadingNewline

        for entry in entries {
            if needsNewline {
                result.append(NSAttributedString(string: "\n", attributes: [
                    .font: monoFont,
                    .paragraphStyle: hangingParagraphStyle,
                ]))
            }
            needsNewline = true

            let entryStart = result.length

            let timestamp = ViewFormatters.timeFormatter.string(from: entry.timestamp)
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
                badgeColor = .labelColor
                messageColor = .labelColor
            case .stderr:
                badge = "ERR"
                badgeColor = .systemRed
                messageColor = .systemRed
            case .system:
                badge = "SYS"
                badgeColor = .systemBlue
                messageColor = .secondaryLabelColor
            }

            result.append(NSAttributedString(string: "\(badge)  ", attributes: [
                .font: badgeFont,
                .foregroundColor: badgeColor,
                .paragraphStyle: hangingParagraphStyle,
            ]))

            result.append(NSAttributedString(string: entry.message, attributes: [
                .font: monoFont,
                .foregroundColor: messageColor,
                .paragraphStyle: hangingParagraphStyle,
            ]))

            lengths.append(result.length - entryStart)
        }

        return (result, lengths)
    }
}
