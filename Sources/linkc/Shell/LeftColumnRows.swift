import LinkCKit
import SwiftUI

/// Where a row sits under its project: a middle child draws `├` and continues the line with `│`, the
/// last draws `└`.
enum TreeBranch {
    case middle, last

    var glyph: String { self == .middle ? "├ " : "└ " }
    var continuation: String { self == .middle ? "│ " : "  " }
}

/// One row under a project: tree line, status glyph, title and its trailing content, with an optional
/// dim second line. Only the glyph and text are the row's button; `trailing` sits beside it, so a hover
/// control there never also runs the row's action.
struct TreeRow<Trailing: View>: View {
    let branch: TreeBranch
    let status: TUIStatus
    let title: String
    var titleTone: Color = Theme.textPrimary
    var detail: String? = nil
    let isSelected: Bool
    var help: String? = nil
    let action: () -> Void
    @ViewBuilder let trailing: (_ hovering: Bool) -> Trailing

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Button(action: action) {
                HStack(alignment: .top, spacing: 0) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(branch.glyph)
                        if detail != nil { Text(branch.continuation) }
                    }
                    .foregroundStyle(Theme.textTertiary)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 0) {
                            Text(status.glyph + " ").foregroundStyle(Theme.tone(status.tone))
                            Text(title).foregroundStyle(titleTone).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 6)
                        }
                        if let detail {
                            Text("  " + detail)
                                .foregroundStyle(Theme.textTertiary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            trailing(hovering).fixedSize()
        }
        .font(Theme.mono())
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .tuiRow(selected: isSelected, hovering: hovering)
        .onHover { hovering = $0 }
        .help(help ?? title)
    }
}

/// A project's own line: `▾/▸`, its name, and a coral `◉ n` while n of its sessions want you. `actions`
/// shows on hover.
struct ProjectHeaderRow<Actions: View>: View {
    let name: String
    let isExpanded: Bool
    let wantsYou: Int
    var help: String? = nil
    let onToggle: () -> Void
    @ViewBuilder let actions: () -> Actions

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 0) {
                    Text((isExpanded ? TUIGlyph.expanded : TUIGlyph.collapsed) + " ").foregroundStyle(Theme.textTertiary)
                    Text(name).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if hovering { actions() }
            if wantsYou > 0 {
                Text(" \(TUIStatus.needsYou.glyph) \(wantsYou)").foregroundStyle(Theme.attention).monospacedDigit()
            }
        }
        .font(Theme.mono())
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .tuiRow(selected: false, hovering: hovering)
        .onHover { hovering = $0 }
        .help(help ?? name)
    }
}

/// One attention entry: glyph, title, the project dim when it fits whole, and a limit's retry on the right.
struct AttentionRow: View {
    let item: AttentionItem
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Text(item.status.glyph + " ").foregroundStyle(Theme.tone(item.status.tone)).fixedSize()
                // The project rides along only when title and project both fit whole: a half-cut
                // " · …" says nothing, and the `.help` already names the project.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 0) {
                        Text(item.title).foregroundStyle(Theme.textPrimary).lineLimit(1).fixedSize()
                        Text(" · " + item.project).foregroundStyle(Theme.textTertiary).lineLimit(1).fixedSize()
                    }
                    Text(item.title).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.tail)
                }
                Spacer(minLength: 6)
                if let trailing = item.trailing {
                    Text(trailing).foregroundStyle(Theme.textTertiary).fixedSize()
                }
            }
            .font(Theme.mono())
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .tuiRow(selected: false, hovering: hovering)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        // The project can be cut from view above; VoiceOver always hears it.
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.title), \(item.project)")
        .help("Go to \(item.title) in \(item.project)")
    }
}

/// The column's foot: the `+ new` launcher, `↓ update` while a build waits, and the `≡ menu` of screens.
struct LeftFooter<New: View, Screens: View>: View {
    let hasUpdate: Bool
    let updateHelp: String
    let onUpdate: () -> Void
    @ViewBuilder let newMenu: () -> New
    @ViewBuilder let screensMenu: () -> Screens

    var body: some View {
        HStack(spacing: 10) {
            newMenu()
            Spacer(minLength: 4)
            if hasUpdate {
                TUITextButton(label: "↓ update", tone: Theme.ui, help: updateHelp, action: onUpdate)
            }
            screensMenu()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}
