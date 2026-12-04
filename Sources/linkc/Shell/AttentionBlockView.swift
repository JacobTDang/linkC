import AppKit
import LinkCKit
import SwiftUI

/// The attention block, pinned under the column's title row: a box in the UI blue with a faint blue wash,
/// the `attention` header with how many want you, and one `AttentionRow` each. Nothing at all while
/// nothing does. The block, and each row in it, slides in from the right edge and back out; with Reduce
/// Motion on it only fades. The box slides without fading, so it stays opaque over the tree moving under
/// it. The caller eases the column when the block appears or goes, keyed on `isShown`; this view eases
/// its rows, keyed on the items, so a row added to a block that stays shown does not ease the column.
struct AttentionBlockView: View {
    let block: AttentionBlock
    let onOpen: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// A row's height: the body font's line plus the row's own padding above and below. Fixed so the
    /// block's cap is a whole number of rows.
    static let rowHeight: CGFloat = {
        let font = NSFont.monospacedSystemFont(ofSize: Theme.bodySize, weight: .regular)
        return ceil(NSLayoutManager().defaultLineHeight(for: font)) + 2 * AttentionRow.verticalPadding
    }()

    var body: some View {
        VStack(spacing: 0) {
            if block.isShown {
                box.transition(boxEntrance)
            }
        }
        // Under Reduce Motion the caller eases nothing, and this is what fades the block.
        .animation(.easeOut(duration: AttentionBlock.slideDuration), value: block.isShown)
        .frame(maxWidth: .infinity)
        // A slide stays inside the column's width; it never paints over the pane beside it.
        .mask(Rectangle().padding(.vertical, -400))
    }

    /// The box slides in and out opaque, or with Reduce Motion fades.
    private var boxEntrance: AnyTransition {
        switch AttentionBlock.entrance(reduceMotion: reduceMotion) {
        case .slide: return .move(edge: .trailing)
        case .fade: return .opacity
        }
    }

    /// A row slides in and out fading, or with Reduce Motion only fades.
    private var rowEntrance: AnyTransition {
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
                            .transition(rowEntrance)
                    }
                }
                .animation(.easeOut(duration: AttentionBlock.slideDuration), value: block.items.map(\.id))
            }
            .frame(height: Self.rowHeight * CGFloat(block.visibleRowCount))
        }
        .padding(1)
        .background(Theme.uiWash)
        // Opaque under the wash: the tree moving past it never shows through.
        .background(Theme.surface)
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
