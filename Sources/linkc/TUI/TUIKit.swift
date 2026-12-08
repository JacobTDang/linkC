import LinkCKit
import SwiftUI

/// A section header: a lowercase title in primary, an optional dim qualifier on the right. With
/// `isOpen` set it shows `▾`/`▸` and the whole line toggles.
struct TUISectionHeader: View {
    /// The header's inset from the column's edge: a row that sits under its title starts here.
    static let horizontalInset: CGFloat = 6

    let title: String
    var qualifier: String? = nil
    var qualifierTone: Color = Theme.textTertiary
    var isOpen: Bool? = nil
    var onToggle: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 0) {
            if let isOpen {
                Text((isOpen ? TUIGlyph.expanded : TUIGlyph.collapsed) + " ").foregroundStyle(Theme.textTertiary)
            }
            Text(title).foregroundStyle(Theme.textPrimary)
            Spacer(minLength: 8)
            if let qualifier {
                Text(qualifier)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(qualifierTone)
                    .monospacedDigit()
            }
        }
        .font(Theme.mono())
        .lineLimit(1)
        .padding(.horizontal, Self.horizontalInset)
        .padding(.top, 12)
        .padding(.bottom, 3)
        .tapping(onToggle)
    }
}

private extension View {
    /// Taps run `action`; with no action the view takes no taps.
    @ViewBuilder
    func tapping(_ action: (() -> Void)?) -> some View {
        if let action {
            contentShape(Rectangle()).onTapGesture(perform: action)
        } else {
            self
        }
    }
}

/// A meter of `cells` character cells, in the UI accent unless told otherwise.
struct TUIMeter: View {
    let percent: Int
    var cells: Int = 8
    var fill: Color = Theme.ui

    var body: some View {
        let bar = Meter.bar(percent: percent, cells: cells)
        (Text(bar.filled).foregroundStyle(fill) + Text(bar.track).foregroundStyle(Theme.textTertiary))
            .font(Theme.mono())
            .fixedSize()
            .accessibilityLabel("\(percent) percent")
    }
}

/// A row's background: the raised step when selected or hovered, and a 2pt UI-accent edge on the left
/// when selected.
private struct TUIRowBackground: ViewModifier {
    let isSelected: Bool
    let hovering: Bool

    func body(content: Content) -> some View {
        content
            .background(isSelected ? Theme.raised : (hovering ? Theme.raisedHover : Color.clear))
            .overlay(alignment: .leading) {
                if isSelected { Rectangle().fill(Theme.ui).frame(width: 2) }
            }
            .contentShape(Rectangle())
    }
}

extension View {
    func tuiRow(selected: Bool, hovering: Bool) -> some View {
        modifier(TUIRowBackground(isSelected: selected, hovering: hovering))
    }
}

/// A word that acts as a button: its tone, brighter under the pointer.
struct TUITextButton: View {
    let label: String
    var tone: Color = Theme.textSecondary
    let help: String
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Theme.mono())
                .foregroundStyle(hovering ? Theme.textPrimary : tone)
                .padding(.horizontal, 3)
                .background(hovering ? Theme.raisedHover : Color.clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// The hint bar's mode badge: dark text on the UI accent.
struct TUIBadge: View {
    let text: String

    var body: some View {
        Text(text)
            .font(Theme.mono(Theme.smallSize, weight: .semibold))
            .foregroundStyle(Theme.surface)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Theme.ui)
    }
}

/// One key hint: the keys in primary, what they do in dim.
struct TUIKeyHintView: View {
    let hint: KeyHint

    var body: some View {
        (Text(hint.keys).foregroundStyle(Theme.textPrimary) + Text(" " + hint.label).foregroundStyle(Theme.textTertiary))
            .font(Theme.mono())
            .fixedSize()
    }
}

/// The braille spinner, one cell wide like every other glyph (braille comes from a fallback font with a
/// wider advance). It turns only while the panel is visible; under Reduce Motion it is a still `●`.
struct TUISpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.panelVisible) private var panelVisible

    var body: some View {
        Group {
            // A theme's own glyph for working is drawn still, in the spinner's place: the spinner would hide it.
            if reduceMotion || !panelVisible || ThemeState.shared.glyphs.working != nil {
                Text(Theme.glyph(.working))
            } else {
                TimelineView(.periodic(from: Date(timeIntervalSinceReferenceDate: 0), by: TUIGlyph.spinnerInterval)) { context in
                    Text(TUIGlyph.spinner(at: context.date))
                }
            }
        }
        .font(Theme.mono())
        .foregroundStyle(Theme.working)
        .frame(width: Theme.cellWidth)
        .accessibilityLabel("working")
    }
}

/// A status glyph in its tone; the braille spinner while the status is working. The caller adds any
/// space after it.
struct TUIStatusGlyph: View {
    let status: TUIStatus

    var body: some View {
        if status == .working {
            TUISpinner()
        } else {
            Text(Theme.glyph(status)).font(Theme.mono()).foregroundStyle(Theme.tone(status.tone))
        }
    }
}

/// A status glyph and the one space after it, at their own width: the text beside it starts a cell on.
struct TUIStatusMark: View {
    let status: TUIStatus

    var body: some View {
        HStack(spacing: 0) {
            TUIStatusGlyph(status: status)
            Text(" ")
        }
        .fixedSize()
    }
}

/// A 1pt divider.
struct Hairline: View {
    let axis: Axis

    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(width: axis == .vertical ? 1 : nil, height: axis == .horizontal ? 1 : nil)
    }
}
