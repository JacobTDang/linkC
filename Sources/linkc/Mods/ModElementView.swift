import AppKit
import LinkCKit
import SwiftUI

/// A mod's elements, drawn in linkC's own TUI style: SF Mono, Theme colors, character-cell meters. A pure
/// view of `ModElement` values: the host decided what they are, and clicks go back through `onClick`.
struct ModElementView: View {
    let elements: [ModElement]
    /// Lay the elements side by side on one line: the bottom bar.
    var inline = false
    let onClick: (ModActionID) -> Void

    var body: some View {
        let nodes = ForEach(Array(elements.enumerated()), id: \.offset) { ModNode(element: $0.element, onClick: onClick) }
        if inline {
            HStack(spacing: Theme.cellWidth) { nodes }.lineLimit(1)
        } else {
            VStack(alignment: .leading, spacing: 2) { nodes }
        }
    }
}

extension ModTone {
    var color: Color {
        switch self {
        case .primary: return Theme.textPrimary
        case .secondary: return Theme.textSecondary
        case .tertiary: return Theme.textTertiary
        case .attention: return Theme.attention
        case .error: return Theme.error
        case .success: return Theme.statusRunning
        }
    }
}

private struct ModNode: View {
    let element: ModElement
    let onClick: (ModActionID) -> Void

    var body: some View {
        switch element {
        case .text(let text, let tone, let bold):
            Text(text)
                .font(Theme.mono(weight: bold ? .semibold : .regular))
                .foregroundStyle(tone.color)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        case .meter(let label, let value, let detail):
            ModMeterLine(label: label, value: value, detail: detail)
        case .list(let items):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { ModListRow(item: $0.element, onClick: onClick) }
            }
        case .image(let path, let maxHeight, let source):
            ModImage(path: path, maxRows: maxHeight, source: source)
        case .markdown(let text):
            ModMarkdown(text: text)
        case .row(let children):
            ModElementView(elements: children, inline: true, onClick: onClick)
        case .column(let children):
            ModElementView(elements: children, onClick: onClick)
        case .button(let title, let action):
            TUITextButton(label: "[\(title)]", tone: Theme.ui, help: title) { onClick(action) }
        case .divider:
            Hairline(axis: .horizontal).padding(.vertical, 3)
        }
    }
}

/// `label  ████░░░░ detail`, the inspector's meter line.
private struct ModMeterLine: View {
    let label: String
    let value: Double
    let detail: String?

    var body: some View {
        HStack(spacing: 0) {
            Text(label.padding(toLength: max(8, label.count + 1), withPad: " ", startingAt: 0)).foregroundStyle(Theme.textSecondary)
            TUIMeter(percent: Int((value * 100).rounded()))
            if let detail { Text(" " + detail).foregroundStyle(Theme.textSecondary).lineLimit(1) }
            Spacer(minLength: 0)
        }
        .font(Theme.mono())
        .accessibilityElement(children: .combine)
    }
}

/// A list row: glyph, title, dim detail. A row with an action is a button.
private struct ModListRow: View {
    let item: ModListItem
    let onClick: (ModActionID) -> Void

    @State private var hovering = false

    var body: some View {
        let row = HStack(spacing: 0) {
            Text((item.glyph ?? " ") + " ").foregroundStyle(Theme.textSecondary).fixedSize()
            Text(item.title).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.tail).layoutPriority(1)
            Spacer(minLength: 6)
            if let detail = item.detail {
                Text(detail).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.tail)
            }
        }
        .font(Theme.mono())
        .padding(.vertical, 1)
        .tuiRow(selected: false, hovering: hovering && item.action != nil)
        .onHover { hovering = $0 }
        .help(item.title + (item.detail.map { " — " + $0 } ?? ""))
        if let action = item.action {
            Button { onClick(action) } label: { row }.buttonStyle(.plain)
        } else {
            row
        }
    }
}

/// An image, at most `maxRows` text rows tall. The host read the file; the picture is decoded here, off the
/// main thread and no bigger than a thumbnail. Where there is no picture, the reason is shown in its place.
private struct ModImage: View {
    static let rowHeight: CGFloat = 16

    /// A decoded picture, handed back from the decoding task.
    private struct Decoded: @unchecked Sendable {
        let result: Result<CGImage, ModImageDecoder.Failure>
    }

    let path: String
    let maxRows: Int?
    let source: ModImageSource

    @State private var problem: String?
    @State private var image: NSImage?

    private var name: String { (path as NSString).lastPathComponent }

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: maxRows.map { CGFloat($0) * Self.rowHeight })
                    .accessibilityLabel(name)
            } else if let problem {
                Text("× " + problem)
                    .font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.error)
            }
        }
        .task(id: source) {
            switch source {
            case .unloaded:
                image = nil
                problem = "\(name) has not been read"
            case .problem(let why):
                image = nil
                problem = why
            case .bytes(let data):
                let decoded = await Task.detached(priority: .userInitiated) {
                    Decoded(result: Result { try ModImageDecoder.thumbnail(from: data) }.mapError { $0 as? ModImageDecoder.Failure ?? .unreadable })
                }.value
                switch decoded.result {
                case .success(let cgImage):
                    image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    problem = nil
                case .failure(.tooManyPixels(let width, let height)):
                    image = nil
                    problem = "\(name) is \(width)×\(height) pixels, over the limit"
                case .failure(.unreadable):
                    image = nil
                    problem = "\(name) is not an image linkC can read"
                }
            }
        }
    }
}

/// Markdown in the TUI's one font: headings in primary and bold, `-` and `*` as bullets, `` `code` `` and
/// emphasis inline.
private struct ModMarkdown: View {
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            ForEach(Array(text.split(separator: "\n", omittingEmptySubsequences: false).enumerated()), id: \.offset) { _, line in
                let heading = line.hasPrefix("#")
                let bullet = line.hasPrefix("- ") || line.hasPrefix("* ")
                let body = heading ? String(line.drop(while: { $0 == "#" }).drop(while: { $0 == " " })) : (bullet ? String(line.dropFirst(2)) : String(line))
                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    if bullet { Text("• ").foregroundStyle(Theme.textTertiary) }
                    Text(inline(body))
                        .fontWeight(heading ? .semibold : .regular)
                        .foregroundStyle(heading ? Theme.textPrimary : Theme.textSecondary)
                }
                .font(Theme.mono())
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .textSelection(.enabled)
    }

    /// The line's emphasis, code and links. Markdown the parser cannot read is shown as written.
    private func inline(_ line: String) -> AttributedString {
        (try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(line)
    }
}
