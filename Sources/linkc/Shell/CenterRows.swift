import LinkCKit
import SwiftUI

/// What a tab chip shows: its status glyph (or `$` for a shell, ` ⧉` once torn off), its label, and a
/// `×` that appears on hover. Plain values and closures, so it can be drawn from fixtures without the
/// app. The chip's fill is `TabChipFill`, drawn behind it.
struct TabChipFace: View {
    let label: String
    /// The glyph before the label: a session that needs you, errs, or works (the spinner).
    var status: TUIStatus?
    /// A plain terminal's `$`, when it has no status glyph.
    var showsShellMark = false
    var isTornOff = false
    let isSelected: Bool
    let hovering: Bool
    /// Whether the label takes clicks. A chip with an AppKit drag source behind it lets the press through
    /// to the source instead.
    var labelHitTests = true
    /// Stops the session; nil for a chip with nothing to close.
    var onClose: (() -> Void)?
    var closeHelp = ""

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                if let status {
                    TUIStatusMark(status: status)
                } else if showsShellMark {
                    Text(Theme.glyph(.shell) + " ").foregroundStyle(Theme.textTertiary)
                }
                Text(label).lineLimit(1).truncationMode(.tail)
                if isTornOff {
                    Text(" ⧉").foregroundStyle(Theme.textTertiary)
                }
            }
            .allowsHitTesting(labelHitTests)
            if let onClose {
                Button(action: onClose) { Text(" ×").foregroundStyle(Theme.textTertiary) }
                    .buttonStyle(.plain)
                    .opacity(hovering ? 1 : 0)
                    .help(closeHelp)
            }
        }
        .font(Theme.mono())
        .foregroundStyle(isSelected ? Theme.textPrimary : Theme.textSecondary)
        .padding(.horizontal, 10)
        .frame(maxWidth: 200)
        .frame(height: 26)
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// The chip's background: raised with a 2pt underline while selected, a hover wash otherwise.
struct TabChipFill: View {
    let isSelected: Bool
    let hovering: Bool
    /// Off in the box of a split on screen, which is lit instead (`TabGroupBox`).
    var underlines = true

    var body: some View {
        (isSelected ? Theme.raised : (hovering ? Theme.raisedHover : Color.clear))
            .overlay(alignment: .bottom) {
                if isSelected, underlines { Rectangle().fill(Theme.ui).frame(height: 2) }
            }
    }
}

/// The box around the tabs of a project's split. It is lit while the split is on screen.
struct TabGroupBox<Tabs: View>: View {
    let isShowing: Bool
    @ViewBuilder let tabs: Tabs

    var body: some View {
        HStack(spacing: 0) { tabs }
            .padding(1)
            .overlay { Rectangle().strokeBorder(isShowing ? Theme.ui : Theme.textTertiary, lineWidth: 1).allowsHitTesting(false) }
            .padding(.horizontal, 4)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Group")
    }
}

/// The selected session's line on the tab row's right: line one, and under it what it takes of the Mac, the subagents
/// slot, and for a session its tokens and spend.
struct SessionLineView<Details: View>: View {
    let line: String
    var usage: String? = nil
    @ViewBuilder let details: Details

    var body: some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(line).foregroundStyle(Theme.textSecondary)
            HStack(spacing: 10) {
                details
                if let usage {
                    Text(usage).foregroundStyle(Theme.textTertiary).monospacedDigit()
                }
            }
        }
        .font(Theme.mono(Theme.smallSize))
        .lineLimit(1)
        // Short and always worth reading whole: the tabs scroll instead.
        .fixedSize(horizontal: true, vertical: false)
    }
}
