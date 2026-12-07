import SwiftUI
import AppKit
import LinkCKit

/// The Terminals screen — every dev terminal, running or exited, with the New Terminal
/// entry point.
struct TerminalsScreen: View {
    let model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            ScreenHeader(title: "Terminals") {
                ChromeButton(systemName: "plus", help: "New terminal") {
                    model.newShellTerminal()
                }
            }

            if model.visibleShellRows.isEmpty && model.restorableShells.isEmpty {
                EmptyHint(
                    title: "No terminals yet",
                    message: "A plain shell in any folder — run your dev servers beside your sessions.",
                    actionLabel: "New terminal"
                ) { model.newShellTerminal() }
            } else {
                ScrollView(.vertical, showsIndicators: false) {
                    TimelineView(.periodic(from: .now, by: 1.0)) { _ in
                        VStack(spacing: 6) {
                            ForEach(model.visibleShellRows) { row in
                                TerminalCard(
                                    row: row,
                                    preview: model.recentOutput(row.id, lines: 3),
                                    onOpen: { model.focus(row.id) },
                                    onStop: { model.stopShell(row.id) },
                                    onRelaunch: { model.relaunchShell(row) },
                                    onDismiss: { model.dismissShell(row.id) }
                                )
                            }
                            // Shells remembered from a previous run — the screen must not
                            // claim "no terminals" while `+ new` > Restore earlier offers these.
                            ForEach(model.restorableShells) { shell in
                                RememberedTerminalCard(
                                    shell: shell,
                                    onRestore: { model.restoreShell(shell) },
                                    onDismiss: { model.forgetShell(shell) }
                                )
                            }
                        }
                        .readingColumn()
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                }
            }
        }
    }
}

/// One dev terminal card on the Terminals screen. Quieter than a claude session row: a small
/// steady dot (no pulse, no glow — urgency is claude's vocabulary), the folder title and path,
/// a live preview. Running shows a hover-revealed stop ✕; exited dims the card, keeps it
/// tappable (scrollback stays inspectable), and offers Relaunch + dismiss. `isSelected` (the
/// sidebar's open item) brightens the plane and hangs an accent hairline off the leading edge.
struct TerminalCard: View {
    let row: ShellRow
    let preview: String
    var isSelected: Bool = false
    let onOpen: () -> Void
    let onStop: () -> Void
    let onRelaunch: () -> Void
    let onDismiss: () -> Void

    @State private var hovering = false

    private var isRunning: Bool { row.state == .running }

    private var dotColor: Color {
        switch row.state {
        case .running: return Theme.textSecondary
        case .exited(let code): return code == 0 ? Theme.textTertiary : Theme.statusError
        }
    }

    private var exitLabel: String? {
        guard case .exited(let code) = row.state else { return nil }
        return code == 0 ? "closed" : "exited"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 8, height: 8)
                    .frame(width: 18, height: 18)  // an 18pt status-dot box, so rows line up
                if let agent = row.detectedAgent {
                    AgentPill(agent: agent)
                        .fixedSize()
                }
                Text(row.title)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(1)
                    .layoutPriority(1)
                Text((row.cwd as NSString).abbreviatingWithTildeInPath)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)

                if let exitLabel {
                    Text(exitLabel)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(dotColor)
                        .fixedSize()
                    Button(action: onRelaunch) {
                        Text("Relaunch")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .fixedSize()   // starved rows must truncate the title, never wrap the action
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Open a fresh shell in this folder")
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss")
                } else {
                    Button(action: onStop) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(Theme.textTertiary)
                            .frame(width: 16, height: 16)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .opacity(hovering ? 1 : 0)
                    .help("Stop terminal")
                }
            }
            PreviewText(text: preview, leadingPadding: 26)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .planeCard(hovering: (hovering && isRunning) || isSelected)
        .overlay(alignment: .leading) {
            if isSelected {
                RoundedRectangle(cornerRadius: 1)
                    .fill(Theme.accent.opacity(0.7))
                    .frame(width: 2)
                    .padding(.vertical, 10)
                    .padding(.leading, 1)
            }
        }
        .opacity(isRunning ? 1 : 0.75)
        .contentShape(RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous))
        .onTapGesture(perform: onOpen)
        .onHover { hovering = $0 }
        .animation(Theme.hoverEase, value: hovering)
        .animation(Theme.hoverEase, value: isSelected)
        .help(isRunning ? "Open \(row.title)" : "View \(row.title)'s last output")
    }
}

/// A remembered shell on the Terminals screen: the card shape of its live siblings, dimmed
/// and preview-less (there's no output yet), with Relaunch as its one action.
struct RememberedTerminalCard: View {
    let actions: RestorableShellActions

    @State private var hovering = false

    init(shell: RestorableShell, onRestore: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.actions = RestorableShellActions(shell: shell, onRestore: onRestore, onDismiss: onDismiss)
    }

    init(shell: RestorableShell, model: AppModel) {
        self.actions = RestorableShellActions(shell: shell, model: model)
    }

    private var shell: RestorableShell { actions.shell }

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Theme.textTertiary)
                .frame(width: 8, height: 8)
                .frame(width: 18, height: 18)
            if let agent = shell.detectedAgent {
                AgentPill(agent: agent)
                    .fixedSize()
            }
            Text(shell.title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.textSecondary)
                .lineLimit(1)
                .layoutPriority(1)
            Text((shell.cwd as NSString).abbreviatingWithTildeInPath)
                .font(.system(size: 11))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 8)
            Button(action: actions.restore) {
                Text("Relaunch")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .fixedSize()
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(actions.restoreHelp)
            Button(action: actions.forget) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Theme.textTertiary)
                    .frame(width: 16, height: 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .opacity(hovering ? 1 : 0)
            .help(actions.forgetHelp)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .planeCard()
        .opacity(0.75)
        .animation(Theme.hoverEase, value: hovering)
        .onHover { hovering = $0 }
    }
}
