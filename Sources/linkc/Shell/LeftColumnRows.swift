import LinkCKit
import SwiftUI

/// One row under a project: status glyph, title and its trailing content, indented so the glyph sits
/// under the first letter of the project's name, or, with `underProject` false, of its section's title.
/// Only the glyph and text are the row's button; `trailing` sits beside it, so a hover control there
/// never also runs the row's action.
struct TreeRow<Trailing: View>: View {
    let status: TUIStatus
    let title: String
    var titleTone: Color = Theme.textPrimary
    /// A project's name sits after its `▾ `; a plain section's title, which has none, sits at the inset.
    var underProject = true
    let isSelected: Bool
    var help: String? = nil
    let action: () -> Void
    @ViewBuilder let trailing: (_ hovering: Bool) -> Trailing

    @State private var hovering = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            Button(action: action) {
                HStack(spacing: 0) {
                    TUIStatusMark(status: status)
                    Text(title).foregroundStyle(titleTone).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            trailing(hovering).fixedSize()
        }
        .font(Theme.mono())
        // The header's own inset, then a project's `▾ `: the glyph lands under the title's first letter.
        .padding(.leading, TUISectionHeader.horizontalInset + (underProject ? 2 * Theme.cellWidth : 0))
        .padding(.trailing, 6)
        .padding(.vertical, 2)
        .tuiRow(selected: isSelected, hovering: hovering)
        .onHover { hovering = $0 }
        .help(help ?? title)
    }
}

/// A project's own line: `▾/▸`, its name, and on the right a coral `◉ n` while n of its sessions want you,
/// else the number of rows it hides while it is collapsed. `actions` shows on hover.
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
                    Text((isExpanded ? TUIGlyph.expanded : TUIGlyph.collapsed) + " ").foregroundStyle(Theme.textTertiary)
                    Text(name).foregroundStyle(Theme.textPrimary).lineLimit(1).truncationMode(.tail)
                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if hovering { actions() }
            if acceptsPermissions {
                Text(" auto").foregroundStyle(Theme.working)
                    .help("linkC says yes to the permission prompts of sessions it started here, except to delete something")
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
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }
}
