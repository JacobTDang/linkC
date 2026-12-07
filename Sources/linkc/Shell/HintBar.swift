import LinkCKit
import SwiftUI

/// The bottom bar: what has focus, linkC's keys for it, and on the right what is working, what needs
/// you, and the inspector's toggle. An error takes the hints' place for a few seconds, or until `×`. While
/// dictation listens the left side is its waveform instead, and an error sits beside it rather than over it.
struct HintBarView: View {
    let badge: FocusBadge
    let hints: [KeyHint]
    let working: Int
    let needsYou: Int
    let error: String?
    /// Set while dictation listens: the bar's left side is the waveform, in place of the badge and the hints.
    let dictation: DictationReadout?
    /// A mod's `$.toast`, shown where the hints are while it lasts; an error or live dictation takes precedence.
    var toast: (text: String, tone: Color)?
    let inspectorShown: Bool
    let onToggleInspector: () -> Void
    let onDismissError: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            if let dictation {
                // The microphone is live: the bar that says so stays, and an error sits beside it.
                DictationBarView(readout: dictation, showsTranscript: error == nil)
            } else {
                TUIBadge(text: badge.rawValue)
            }
            if let error {
                Text("× " + error)
                    .foregroundStyle(Theme.error)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                TUITextButton(label: "×", help: "Dismiss", action: onDismissError)
                Spacer(minLength: 8)
            } else if dictation == nil, let toast {
                Text("◆ " + toast.text)
                    .foregroundStyle(toast.tone)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
            } else if dictation == nil {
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
            working: model.workingCount,
            needsYou: model.needsYouCount,
            error: model.lastError,
            dictation: model.dictation.flatMap {
                $0.state == .listening ? DictationReadout(waveform: $0.waveform, transcript: $0.transcript) : nil
            },
            toast: model.modToast.text.map { ($0, model.modToastTone.color) },
            inspectorShown: columns.inspector != .hidden,
            onToggleInspector: { model.toggleInspector(columns) },
            onDismissError: { model.dismissError() })
    }
}

private extension ModTone {
    var color: Color {
        switch self {
        case .primary: return Theme.textPrimary
        case .secondary: return Theme.textSecondary
        case .tertiary: return Theme.textTertiary
        case .attention: return Theme.attention
        case .error: return Theme.error
        case .success: return Theme.statusRunning
        }
    }
}
