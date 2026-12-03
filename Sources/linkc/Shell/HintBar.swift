import LinkCKit
import SwiftUI

/// The bottom bar: what has focus, linkC's keys for it, and on the right what is working, what needs
/// you, and the inspector's toggle. An error takes the hints' place for a few seconds, or until `×`.
struct HintBarView: View {
    let badge: FocusBadge
    let hints: [KeyHint]
    let working: Int
    let needsYou: Int
    let error: String?
    let inspectorShown: Bool
    let onToggleInspector: () -> Void
    let onDismissError: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            TUIBadge(text: badge.rawValue)
            if let error {
                Text("× " + error)
                    .foregroundStyle(Theme.error)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                TUITextButton(label: "×", help: "Dismiss", action: onDismissError)
                Spacer(minLength: 8)
            } else {
                GeometryReader { geometry in
                    HStack(spacing: Theme.cellWidth * 2) {
                        ForEach(KeyHints.fitting(hints, columns: Int(geometry.size.width / Theme.cellWidth))) {
                            TUIKeyHintView(hint: $0)
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                }
            }
            if working > 0 {
                HStack(spacing: 0) {
                    TUISpinner()
                    Text(" \(working) working").foregroundStyle(Theme.textSecondary)
                }
                .fixedSize()
            }
            if needsYou > 0 {
                Text("◉ \(needsYou) needs you").foregroundStyle(Theme.attention).fixedSize()
            }
            TUITextButton(label: "▐", tone: inspectorShown ? Theme.ui : Theme.textTertiary,
                          help: inspectorShown ? "Hide the inspector" : "Show the inspector",
                          action: onToggleInspector)
        }
        .font(Theme.mono())
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 26)
    }
}

/// The hint bar with live counts.
struct HintBarHost: View {
    let model: AppModel
    let columns: ShellColumns

    var body: some View {
        // Observable state re-renders this on its own; the signal covers what is not observable
        // (inbox files, the rate-limit clock), so the counts below stay current.
        let _ = model.sidebarSignal.signal
        let badge = FocusBadge.of(promptFocused: model.promptBarFocused, screenOpen: model.activeScreen != nil,
                                  boardShowing: model.boardProject != nil, hasProject: model.currentProject != nil)
        HintBarView(
            badge: badge,
            hints: KeyHints.hints(for: badge),
            working: model.sessions.count { $0.state == .working },
            needsYou: model.needsYouCount,
            error: model.lastError,
            inspectorShown: columns.inspector != .hidden,
            onToggleInspector: { model.toggleInspector(columns) },
            onDismissError: { model.dismissError() })
    }
}
