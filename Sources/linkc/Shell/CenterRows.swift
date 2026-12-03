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
    /// Stops the session or closes the split; nil for a chip with nothing to close.
    var onClose: (() -> Void)?
    var closeHelp = ""

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 0) {
                if let status {
                    TUIStatusGlyph(status: status)
                    Text(" ")
                } else if showsShellMark {
                    Text("$ ").foregroundStyle(Theme.textTertiary)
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

    var body: some View {
        (isSelected ? Theme.raised : (hovering ? Theme.raisedHover : Color.clear))
            .overlay(alignment: .bottom) {
                if isSelected { Rectangle().fill(Theme.ui).frame(height: 2) }
            }
    }
}

/// The selected session's line on the tab row's right: line one, and for a session a second row with the
/// subagents slot and the session's tokens and spend. A shell has line one only.
struct SessionLineView<Subagents: View>: View {
    let line: String
    private let hasDetailRow: Bool
    private let usage: String?
    private let subagents: Subagents

    /// A session's line: `line`, and under it `subagents` (a menu, or nothing) and `usage`.
    init(line: String, usage: String? = nil, @ViewBuilder subagents: () -> Subagents) {
        self.line = line
        self.usage = usage
        self.subagents = subagents()
        self.hasDetailRow = true
    }

    var body: some View {
        if hasDetailRow {
            VStack(alignment: .trailing, spacing: 1) {
                Text(line).foregroundStyle(Theme.textSecondary)
                HStack(spacing: 10) {
                    subagents
                    if let usage {
                        Text(usage).foregroundStyle(Theme.textTertiary).monospacedDigit()
                    }
                }
            }
            .font(Theme.mono(Theme.smallSize))
            .lineLimit(1)
            // Short and always worth reading whole: the tabs scroll instead.
            .fixedSize(horizontal: true, vertical: false)
        } else {
            Text(line)
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

extension SessionLineView where Subagents == EmptyView {
    /// A shell's line: one line, nothing under it.
    init(line: String) {
        self.line = line
        self.usage = nil
        self.subagents = EmptyView()
        self.hasDetailRow = false
    }
}
