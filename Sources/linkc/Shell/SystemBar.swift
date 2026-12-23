import LinkCKit
import SwiftUI

/// The line across the top of the panel: the Mac's processor, memory and network, whether the API answers, and
/// on the right what linkC and everything under it take. A narrow panel drops whole items. Dragging it moves
/// the window.
struct SystemBarView: View {
    static let height: CGFloat = 22
    private static let inset: CGFloat = 10

    let content: SystemBarContent

    var body: some View {
        GeometryReader { geometry in
            let layout = content.fitting(columns: max(0, Int((geometry.size.width - 2 * Self.inset) / Theme.smallCellWidth)))
            HStack(spacing: 0) {
                HStack(spacing: Theme.smallCellWidth * CGFloat(SystemBarContent.gap)) {
                    ForEach(layout.leading) { SystemBarItemView(item: $0) }
                }
                Spacer(minLength: 0)
                if let trailing = layout.trailing {
                    SystemBarItemView(item: trailing)
                }
            }
            .padding(.horizontal, Self.inset)
            .frame(maxHeight: .infinity)
        }
        .frame(height: Self.height)
        .font(Theme.mono(Theme.smallSize))
        .background(WindowDragHandle())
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
            SystemBarView(content: model.systemMonitor.content)
            Hairline(axis: .horizontal)
        }
        // Opaque: a background just under the bar (a selected tab's) reaches up into the title bar's strip.
        .background(Theme.surface)
    }
}
