import AppKit
import LinkCKit
import SwiftUI

/// The attention block, pinned under the column's title row: a box in the UI blue with a faint blue wash,
/// the `attention` header with how many want you, and one `AttentionRow` each. Nothing at all while
/// nothing does. The block, and each row in it, slides in from the right edge and back out; with Reduce
/// Motion on it only fades. The animation is scoped to this view, keyed on the items, so nothing else in
/// the column eases because of it.
struct AttentionBlockView: View {
    let block: AttentionBlock
    let onOpen: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A row's height: the body font's line plus the row's own 2pt above and below. Fixed so the block's
    /// cap is a whole number of rows.
    static let rowHeight: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: Theme.bodySize, weight: .regular)
        return ceil(NSLayoutManager().defaultLineHeight(for: font)) + 4
    }()

    /// The wash inside the box.
    private static let wash = Theme.ui.opacity(0.1)

    var body: some View {
        VStack(spacing: 0) {
            if block.isShown {
                box.transition(entrance)
            }
        }
        .animation(.easeOut(duration: AttentionBlock.slideDuration), value: block.items.map(\.id))
        .frame(maxWidth: .infinity)
        // A slide stays inside the column's width; it never paints over the pane beside it.
        .mask(Rectangle().padding(.vertical, -400))
    }

    private var entrance: AnyTransition {
        switch AttentionBlock.entrance(reduceMotion: reduceMotion) {
        case .slide: return .move(edge: .trailing).combined(with: .opacity)
        case .fade: return .opacity
        }
    }

    private var box: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView(.vertical, showsIndicators: block.scrolls) {
                VStack(spacing: 0) {
                    ForEach(block.items) { item in
                        AttentionRow(item: item) { onOpen(item.id) }
                            .frame(height: Self.rowHeight)
                            .transition(entrance)
                    }
                }
            }
            .frame(height: Self.rowHeight * CGFloat(block.visibleRowCount))
        }
        .padding(1)
        .background(Self.wash)
        .overlay(Rectangle().strokeBorder(Theme.ui, lineWidth: 1))
        .padding(.horizontal, TUISectionHeader.horizontalInset)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private var header: some View {
        HStack(spacing: 0) {
            Text("attention").foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 8)
            Text(block.qualifier)
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.ui)
                .monospacedDigit()
        }
        .font(Theme.mono())
        .lineLimit(1)
        .padding(.horizontal, 6)
        .padding(.top, 4)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("attention, \(block.qualifier)")
        .accessibilityAddTraits(.isHeader)
    }
}
