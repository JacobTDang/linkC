import LinkCKit
import SwiftUI

/// One row under a project or a section: status glyph, title and its trailing content. The glyph sits under the
/// first letter of the name above it, so the column has two left edges: names and glyphs, then titles.
/// Only the glyph and text are the row's button; `trailing` sits beside it, so a hover control there
/// never also runs the row's action.
struct TreeRow<Trailing: View>: View {
    let status: TUIStatus
    let title: String
    let isSelected: Bool
    let help: String
    /// What VoiceOver says after the title.
    let spoken: Text
    /// Under a worktree's line, one step in from the project's own rows.
    var isNested = false
    let action: () -> Void
    @ViewBuilder let trailing: (_ hovering: Bool) -> Trailing

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Button(action: action) {
                HStack(spacing: 0) {
                    TUIStatusMark(status: status)
                    Text(title)
                        .foregroundStyle(SidebarRowText.isBright(status, isSelected: isSelected) ? Theme.textPrimary : Theme.textSecondary)
                        .lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(spoken)
            trailing(hovering).fixedSize()
        }
        .font(Theme.mono())
        .padding(.leading, isNested ? WorktreeHeaderRow<EmptyView>.indent : 0)
        .padding(.horizontal, TUISectionHeader.horizontalInset)
        .padding(.vertical, 2)
        .tuiRow(selected: isSelected, hovering: hovering)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// A project's own line: its name, the one bold text in the tree, and on the right, while it is collapsed, how many
/// rows it hides (a coral `◉ n` while n of them want you) and a `▸`. `actions` and an open one's `▾` show on hover.
struct ProjectHeaderRow<Actions: View>: View {
    let name: String
    let isExpanded: Bool
    let wantsYou: Int
    /// The sessions and terminals under it: counted only while it is collapsed.
    let rowCount: Int
    /// Marks a project whose permission prompts linkC accepts, so that it never does so unnoticed.
    var acceptsPermissions = false
    var help: String? = nil
    let onToggle: () -> Void
    @ViewBuilder let actions: () -> Actions

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 0) {
                    Text(name).fontWeight(.semibold).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "expanded" : "collapsed")
            if hovering { actions() }
            if acceptsPermissions {
                Text(" auto").font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textSecondary)
                    .help("linkC says yes to the permission prompts of sessions it started here and in this repo's worktrees, except to delete something")
            }
            switch ProjectHeaderTrailing.of(wantsYou: wantsYou, rowCount: rowCount, isExpanded: isExpanded) {
            case .wantsYou(let count):
                Text(" \(Theme.glyph(.needsYou)) \(count)").foregroundStyle(Theme.attention).monospacedDigit()
            case .hidden(let count):
                Text(" \(count)").foregroundStyle(Theme.textTertiary).monospacedDigit()
                    .accessibilityLabel("\(count) hidden")
            case .none:
                EmptyView()
            }
            if hovering || !isExpanded {
                Button(action: onToggle) {
                    Text(" " + (isExpanded ? TUIGlyph.expanded : TUIGlyph.collapsed)).foregroundStyle(Theme.textTertiary)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true) // the name's button says and does the same
            }
        }
        .font(Theme.mono())
        .padding(.horizontal, TUISectionHeader.horizontalInset)
        .padding(.vertical, 2)
        .tuiRow(selected: false, hovering: hovering)
        .onHover { hovering = $0 }
        .help(help ?? name)
    }
}

/// A git worktree's line in its repo's project: its name, dim, under the project's titles. It never folds: the project
/// does. `actions` show on hover.
struct WorktreeHeaderRow<Actions: View>: View {
    /// A status glyph and its space: the step a worktree's line and rows are set in by.
    static var indent: CGFloat { 2 * Theme.cellWidth }

    let name: String
    /// Marks a worktree whose prompts linkC accepts on its own setting; one its project covers says nothing.
    let acceptsPermissions: Bool
    let help: String
    @ViewBuilder let actions: () -> Actions

    @State private var hovering = false

    var body: some View {
        HStack(spacing: 0) {
            Text(name).foregroundStyle(Theme.textTertiary).lineLimit(1).truncationMode(.middle)
                .accessibilityLabel("worktree \(name)")
            Spacer(minLength: 6)
            if hovering { actions() }
            if acceptsPermissions {
                Text(" auto").font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textSecondary)
                    .help("linkC says yes to the permission prompts of sessions it started in this worktree, except to delete something")
            }
        }
        .font(Theme.mono())
        .padding(.leading, Self.indent)
        .padding(.horizontal, TUISectionHeader.horizontalInset)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .tuiRow(selected: false, hovering: hovering)
        .onHover { hovering = $0 }
        .help(help)
    }
}

/// One attention entry: glyph, title, the project dim when it fits whole, and a limit's retry on the right.
struct AttentionRow: View {
    /// The row's padding above and below its text; the attention block sizes its rows by it.
    static let verticalPadding: CGFloat = 2

    let item: AttentionItem
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 0) {
                Text(Theme.glyph(item.status) + " ").foregroundStyle(Theme.tone(item.status.tone)).fixedSize()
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
            .padding(.vertical, Self.verticalPadding)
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
        // A menu draws its label a little inside its own edges: this puts both words on the column's.
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
    }
}
