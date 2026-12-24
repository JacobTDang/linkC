import LinkCKit
import SwiftUI

/// The line across the top of the panel: the Mac's processor, memory and network, whether the API answers, then
/// mods' lines, and on the right what linkC and everything under it take. A narrow panel drops whole items. Dragging
/// it moves the window.
struct SystemBarView: View {
    static let height: CGFloat = 22
    private static let inset: CGFloat = 10

    let content: SystemBarContent
    /// What mods draw in the bar, and what a click on one opens; nil where it opens nothing.
    var modLines: [ModSurface] = []
    var onModClick: (ModActionID, ModSurface) -> Void = { _, _ in }
    var opening: (ModSurface) -> (() -> Void)? = { _ in nil }

    @State private var modWidth: CGFloat = 0

    private var spacing: CGFloat { Theme.smallCellWidth * CGFloat(SystemBarContent.gap) }

    private var lines: some View {
        HStack(spacing: spacing) {
            ForEach(modLines) { line in
                ModTopLine(line: line, open: opening(line)) { onModClick($0, line) }
            }
        }
        .fixedSize()
    }

    var body: some View {
        GeometryReader { geometry in
            let layout = content.fitting(columns: max(0, Int((geometry.size.width - 2 * Self.inset) / Theme.smallCellWidth)),
                                         beside: Int((modWidth / Theme.smallCellWidth).rounded(.up)))
            HStack(spacing: 0) {
                HStack(spacing: spacing) {
                    ForEach(layout.leading) { SystemBarItemView(item: $0) }
                }
                Spacer(minLength: 0)
                HStack(spacing: spacing) {
                    if layout.showsModLines { lines }
                    if let trailing = layout.trailing { SystemBarItemView(item: trailing) }
                }
            }
            .padding(.horizontal, Self.inset)
            .frame(maxHeight: .infinity)
        }
        .frame(height: Self.height)
        // Measured apart from the bar: lines that do not fit are not drawn, and still have a width.
        .background {
            lines.hidden().onGeometryChange(for: CGFloat.self) { $0.size.width } action: { modWidth = $0 }
        }
        .font(Theme.mono(Theme.smallSize))
        .background(WindowDragHandle())
    }
}

/// A mod's line. A click on it, outside a button of its own, opens the mod's tab.
private struct ModTopLine: View {
    let line: ModSurface
    let open: (() -> Void)?
    let onClick: (ModActionID) -> Void

    @State private var hovering = false

    var body: some View {
        let elements = ModElementView(elements: line.elements, inline: true, onClick: onClick).lineLimit(1)
            .environment(\.modTextIsSelectable, false)
            .environment(\.modTextSize, Theme.smallSize)
        if let open {
            elements
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .brightness(hovering ? 0.2 : 0)
                .onHover { hovering = $0 }
                .onTapGesture(perform: open)
                .help("Open \(line.mod.name)")
                .accessibilityAddTraits(.isButton)
        } else {
            elements
        }
    }
}

private struct SystemBarItemView: View {
    let item: SystemBarContent.Item

    var body: some View {
        item.spans.reduce(Text("")) { $0 + Text($1.text).foregroundStyle(color($1.tone)) }
            .lineLimit(1)
            .fixedSize()
            // Over the words: behind them, the text would take the click and the window would not move. The
            // help goes on the handle, which is what the pointer is on.
            .overlay { WindowDragHandle().help(item.help) }
    }

    private func color(_ tone: SystemBarContent.Tone) -> Color {
        switch tone {
        case .label: return Theme.textTertiary
        case .value: return Theme.textSecondary
        case .warning: return Theme.contextWarn
        case .error: return Theme.error
        }
    }
}

/// The bar with the monitor's words. Its body alone reads them, so a changed figure redraws the bar and nothing
/// else.
struct SystemBarHost: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            SystemBarView(content: model.systemMonitor.content,
                          modLines: model.modHost?.surfaces(.topBar, project: model.currentProject) ?? [],
                          onModClick: { model.modHost?.perform($0, in: $1) }, opening: opening)
            Hairline(axis: .horizontal)
        }
        // Opaque: a background just under the bar (a selected tab's) reaches up into the title bar's strip.
        .background(Theme.surface)
    }

    /// Opens the tab of the line's mod in the project that shows. None for a mod with no tab, or with no project
    /// open to show it in.
    private func opening(_ line: ModSurface) -> (() -> Void)? {
        guard let project = model.currentProject, let tab = model.modHost?.tab(besideLine: line, project: project) else { return nil }
        return { model.showModTab(surfaceID: tab.id, in: project) }
    }
}
