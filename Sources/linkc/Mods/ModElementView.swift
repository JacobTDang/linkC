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
        let nodes = ForEach(Array(elements.enumerated()), id: \.offset) { item in
            ModNode(element: item.element, onClick: onClick)
                .padding(.top, !inline && item.element.endsItsLines ? 5 : 0)
                .padding(.bottom, !inline && item.element.endsItsLines ? 9 : 0)
        }
        if inline {
            HStack(alignment: elements.contains(where: \.isGraph) ? .top : .center, spacing: Theme.cellWidth) { nodes }.lineLimit(1)
        } else {
            VStack(alignment: .leading, spacing: 2) { nodes }
        }
    }
}

private extension ModElement {
    /// A meter with no label belongs to the lines above it: it has a little room there, and a wider gap to what follows.
    var endsItsLines: Bool {
        if case .meter(let label, _, _, _, _) = self { return label.isEmpty }
        return false
    }

    var isGraph: Bool {
        if case .graph = self { return true }
        return false
    }
}

extension EnvironmentValues {
    /// Off where a click on a mod's text does something: selecting text would take the click.
    @Entry var modTextIsSelectable = true
    @Entry var modTextSize = Theme.bodySize
    /// On beside the usage meters: a mod's meter is drawn as they are, its bar as long as the line leaves room for.
    @Entry var modMetersFillTheLine = false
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
        case .working: return Theme.working
        }
    }

    /// The colour an element draws in: its own `#RRGGBB` when it has one, else its tone's, else `fallback`.
    static func color(_ tone: ModTone?, _ color: ModColor?, fallback: Color) -> Color {
        color?.color ?? tone?.color ?? fallback
    }
}

extension ModBadge {
    /// The label's colour: the fill, faint, and the text.
    var drawColor: Color { ModTone.color(tone, color, fallback: Theme.textSecondary) }
}

/// A `Badge`: one short label in a pill filled with its colour, faint, and written in it.
struct ModBadgeView: View {
    let badge: ModBadge

    var body: some View {
        Text(badge.text)
            .font(Theme.mono(Theme.smallSize, weight: .semibold))
            .foregroundStyle(badge.drawColor)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .background(Capsule().fill(badge.drawColor.opacity(0.18)))
            .accessibilityLabel(badge.text)
    }
}

private struct ModNode: View {
    let element: ModElement
    let onClick: (ModActionID) -> Void

    @Environment(\.modTextIsSelectable) private var isSelectable
    @Environment(\.modTextSize) private var textSize

    var body: some View {
        switch element {
        case .text(let text, let tone, let bold, let color):
            let words = Text(text)
                .font(Theme.mono(textSize, weight: bold ? .semibold : .regular))
                .foregroundStyle(ModTone.color(tone, color, fallback: Theme.textPrimary))
                .fixedSize(horizontal: false, vertical: true)
            if isSelectable { words.textSelection(.enabled) } else { words }
        case .meter(let label, let value, let detail, let tone, let color):
            ModMeterLine(label: label, value: value, detail: detail, fill: ModTone.color(tone, color, fallback: Theme.ui),
                         detailColor: ModTone.color(tone, color, fallback: Theme.textSecondary))
        case .graph(let label, let detail, let points, let tone, let color):
            ModGraph(label: label, detail: detail, points: points, line: ModTone.color(tone, color, fallback: Theme.ui),
                     detailColor: ModTone.color(tone, color, fallback: Theme.textPrimary))
        case .list(let items):
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { ModListRow(item: $0.element, onClick: onClick) }
            }
        case .image(let path, let maxHeight, let source):
            ModImage(path: path, maxRows: maxHeight, source: source)
        case .video(let path, let maxHeight, let source):
            ModVideo(path: path, maxRows: maxHeight, source: source)
        case .audio(let path, let title, let source):
            ModAudio(path: path, title: title, source: source)
        case .markdown(let text):
            ModMarkdown(text: text)
        case .row(let children):
            ModElementView(elements: children, inline: true, onClick: onClick)
        case .column(let children):
            ModElementView(elements: children, onClick: onClick)
        case .button(let title, let action, let tone, let color):
            TUITextButton(label: "[\(title)]", tone: ModTone.color(tone, color, fallback: Theme.ui), help: title) { onClick(action) }
        case .badge(let badge):
            ModBadgeView(badge: badge)
        case .divider:
            Hairline(axis: .horizontal).padding(.vertical, 3)
        }
    }
}

/// `label  ████░░░░ detail`, the inspector's meter line. A tone or colour fills the bar and writes the detail. With no
/// label the bar starts at the edge.
private struct ModMeterLine: View {
    let label: String
    let value: Double
    let detail: String?
    let fill: Color
    let detailColor: Color

    @Environment(\.modMetersFillTheLine) private var fillsTheLine

    var body: some View {
        let percent = Int((value * 100).rounded())
        HStack(spacing: 0) {
            if !label.isEmpty {
                Text(label.padding(toLength: max(8, label.count + 1), withPad: " ", startingAt: 0)).foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
            }
            if fillsTheLine {
                UsageBar(percent: percent, fill: fill).frame(minWidth: 24, maxWidth: .infinity)
            } else {
                TUIMeter(percent: percent, fill: fill)
            }
            if let detail { Text(" " + detail).foregroundStyle(detailColor).lineLimit(1).fixedSize(horizontal: fillsTheLine, vertical: false) }
            if !fillsTheLine { Spacer(minLength: 0) }
        }
        .font(Theme.mono())
        .accessibilityElement(children: .combine)
    }
}

/// A figure over time: its label, dim, the figure now, and a line over its faint area that ends in a dot. It takes the
/// width it is given, so graphs in one row share it evenly.
private struct ModGraph: View {
    private static let height: CGFloat = 26
    private static let lineWidth: CGFloat = 1.5
    private static let dot: CGFloat = 4

    let label: String
    let detail: String?
    let points: [Double]
    let line: Color
    let detailColor: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(label).foregroundStyle(Theme.textTertiary)
            if let detail { Text(detail).fontWeight(.semibold).foregroundStyle(detailColor) }
            Canvas { context, size in draw(in: &context, size: size) }
                .frame(height: Self.height)
                .padding(.top, 3)
        }
        .font(Theme.mono())
        .lineLimit(1)
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        // Room for the dot at the end and for half the line at the top and bottom.
        let inset = Self.dot / 2
        let room = CGSize(width: size.width - inset, height: size.height - 2 * inset)
        let along = ModGraphLine.points(points, in: room).map { CGPoint(x: $0.x, y: $0.y + inset) }
        context.fill(Path(CGRect(x: 0, y: size.height - 1, width: size.width, height: 1)), with: .color(Theme.hairline))
        guard let first = along.first, let last = along.last else { return }
        var area = Path()
        area.addLines([CGPoint(x: first.x, y: size.height)] + along + [CGPoint(x: last.x, y: size.height)])
        area.closeSubpath()
        context.fill(area, with: .linearGradient(Gradient(colors: [line.opacity(0.32), line.opacity(0.04)]),
                                                 startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
        var stroke = Path()
        stroke.addLines(along)
        context.stroke(stroke, with: .color(line), style: StrokeStyle(lineWidth: Self.lineWidth, lineCap: .round, lineJoin: .round))
        context.fill(Path(ellipseIn: CGRect(x: last.x - inset, y: last.y - inset, width: Self.dot, height: Self.dot)), with: .color(line))
    }
}

/// A list row: glyph, title, dim detail. A row with an action is a button.
private struct ModListRow: View {
    let item: ModListItem
    let onClick: (ModActionID) -> Void

    @State private var hovering = false

    var body: some View {
        let row = HStack(spacing: 0) {
            if item.running {
                TUIRunningMark()
                Text(" ").fixedSize()
            } else {
                Text((item.glyph ?? " ") + " ").foregroundStyle(Theme.textSecondary).fixedSize()
            }
            Text(item.title).foregroundStyle(ModTone.color(item.tone, item.color, fallback: Theme.textPrimary)).lineLimit(1).truncationMode(.tail).layoutPriority(1)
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
///
/// A picture stays drawn across redraws: it is decoded again only when the file's bytes change, and until the
/// new one is ready the old one stays. A view made again (the element moved in the mod's tree) finds the
/// picture in `ModImageCache` rather than decoding it again. Before the first picture, a dim `loading` line.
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
        // The task hangs off a view that is always there. On a `Group` whose content is empty (no picture and no
        // problem yet, which is how every image starts) SwiftUI runs no `.task` at all, so the picture was never
        // decoded and nothing was drawn.
        ZStack(alignment: .topLeading) {
            if let picture = image ?? ModImageCache.shared.image(path: path, source: source) {
                Image(nsImage: picture)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxHeight: maxRows.map { CGFloat($0) * Self.rowHeight })
                    .accessibilityLabel(name)
            } else if let problem {
                Text("× " + problem)
                    .font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.error)
            } else {
                Text("loading " + name)
                    .font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textTertiary)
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
                if let cached = ModImageCache.shared.image(path: path, source: source) {
                    image = cached
                    problem = nil
                    return
                }
                // The picture already drawn stays until this one is ready.
                let decoded = await Task.detached(priority: .userInitiated) {
                    Decoded(result: Result { try ModImageDecoder.thumbnail(from: data) }.mapError { $0 as? ModImageDecoder.Failure ?? .unreadable })
                }.value
                guard !Task.isCancelled else { return }
                switch decoded.result {
                case .success(let cgImage):
                    let picture = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
                    ModImageCache.shared.store(picture, path: path, bytes: data)
                    image = picture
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

/// The pictures mods' images were last decoded to, by path, each with the bytes it was decoded from: a view of
/// the same file with the same bytes shows it at once. Held to a memory budget; what it drops is decoded again.
@MainActor
final class ModImageCache {
    static let shared = ModImageCache()

    private final class Entry {
        let bytes: Data
        let image: NSImage

        init(bytes: Data, image: NSImage) {
            self.bytes = bytes
            self.image = image
        }
    }

    private let cache: NSCache<NSString, Entry> = {
        let cache = NSCache<NSString, Entry>()
        cache.totalCostLimit = 256 * 1024 * 1024
        return cache
    }()

    /// The picture for `path`, when it was decoded from exactly the bytes `source` holds.
    func image(path: String, source: ModImageSource) -> NSImage? {
        guard case .bytes(let bytes) = source, let entry = cache.object(forKey: path as NSString), entry.bytes == bytes else { return nil }
        return entry.image
    }

    func store(_ image: NSImage, path: String, bytes: Data) {
        let pixels = image.representations.first.map { $0.pixelsWide * $0.pixelsHigh } ?? 0
        cache.setObject(Entry(bytes: bytes, image: image), forKey: path as NSString, cost: pixels * 4 + bytes.count)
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
