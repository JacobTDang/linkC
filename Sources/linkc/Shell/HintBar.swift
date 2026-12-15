import LinkCKit
import SwiftUI

/// The bottom bar: what has focus, linkC's keys for it, and on the right what is working, what needs
/// you, and the inspector's toggle. An error takes the hints' place for a few seconds, or until `×`. While
/// dictation listens the left side is its waveform instead, and an error sits beside it rather than over it.
///
/// Room goes to linkC's own items first: the badge, the counts and the toggle never shrink, and an error or a
/// toast takes what it needs next. Mods' widgets come after them, each in a slot of its own (`ModBarSlot`) at
/// most 40 cells wide that cuts its line with … and never draws outside it. The hints take what is left, and
/// drop from the end when it is not enough for all of them.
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
    /// What mods draw in the bar: one line each, right of the hints and left of the counts.
    var modWidgets: [ModSurface] = []
    var onModClick: (ModActionID, ModSurface) -> Void = { _, _ in }
    let inspectorShown: Bool
    /// What the right column is, for the toggle's help: "the inspector" or "the mod canvas".
    let rightName: String
    let onToggleInspector: () -> Void
    let onDismissError: () -> Void
    /// Opens the Settings page an error or toast names ("… in Settings > Mods").
    let onOpenSettings: (SettingsCategory) -> Void

    /// `open` beside a message that names a Settings page.
    @ViewBuilder private func settingsLink(in text: String) -> some View {
        if let category = SettingsCategory(referenceIn: text) {
            TUITextButton(label: "open", tone: Theme.ui, help: "Open Settings > \(category.label.capitalized)") {
                onOpenSettings(category)
            }
            .fixedSize()
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            if let dictation {
                // The microphone is live: the bar that says so stays, and an error sits beside it.
                DictationBarView(readout: dictation, showsTranscript: error == nil)
            } else {
                TUIBadge(text: badge.rawValue).fixedSize()
            }
            if let error {
                Text("× " + error)
                    .foregroundStyle(Theme.error)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .layoutPriority(2)
                settingsLink(in: error)
                TUITextButton(label: "×", help: "Dismiss", action: onDismissError).fixedSize()
                Spacer(minLength: 8)
            } else if dictation == nil, let toast {
                Text("◆ " + toast.text)
                    .foregroundStyle(toast.tone)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .layoutPriority(2)
                settingsLink(in: toast.text)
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
                // As wide as all the hints, or narrower when the bar is: they drop from the end then.
                .frame(minWidth: 0, maxWidth: CGFloat(KeyHints.columns(hints)) * Theme.cellWidth)
                .clipped()
                Spacer(minLength: 0)
            }
            ForEach(modWidgets) { widget in
                ModBarSlot(cap: Theme.cellWidth * 40) {
                    ModElementView(elements: widget.elements, inline: true) { onModClick($0, widget) }
                        .truncationMode(.tail)
                }
                .clipped()
                .layoutPriority(1)
            }
            if working > 0 {
                HStack(spacing: 0) {
                    TUISpinner()
                    Text(" \(working) working").foregroundStyle(Theme.textSecondary)
                }
                .fixedSize()
            }
            if needsYou > 0 {
                Text("\(Theme.glyph(.needsYou)) \(needsYou) needs you").foregroundStyle(Theme.attention).fixedSize()
            }
            TUITextButton(label: "▐", tone: inspectorShown ? Theme.ui : Theme.textTertiary,
                          help: (inspectorShown ? "Hide " : "Show ") + rightName,
                          action: onToggleInspector)
                .fixedSize()
        }
        .font(Theme.mono())
        .lineLimit(1)
        .padding(.horizontal, 10)
        .frame(height: 26)
    }
}

/// A mod's bar widget's own slot: as wide as the widget's line, at most `cap`, and narrower when the bar has
/// no more room, where the line is cut with …. What cannot be cut (a meter, a button) is clipped by the slot
/// rather than drawn over its neighbours.
struct ModBarSlot: Layout {
    let cap: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let line = subviews.first else { return .zero }
        let width = max(0, min(line.sizeThatFits(.unspecified).width, cap, proposal.width ?? .infinity))
        return CGSize(width: width, height: line.sizeThatFits(ProposedViewSize(width: width, height: proposal.height)).height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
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
        let navigationToast = model.navigationMessage.text.map { ($0, Theme.textSecondary) }
        HintBarView(
            badge: badge,
            hints: NavigationShortcut.hints + KeyHints.hints(for: badge),
            working: model.workingCount,
            needsYou: model.needsYouCount,
            error: model.lastError,
            dictation: model.dictation.flatMap {
                $0.state == .listening ? DictationReadout(waveform: $0.waveform, transcript: $0.transcript) : nil
            },
            toast: navigationToast ?? model.modToast.text.map { ($0, model.modToastTone.color) },
            modWidgets: model.modHost?.surfaces(.bar, project: model.currentProject) ?? [],
            onModClick: { model.modHost?.perform($0, in: $1) },
            inspectorShown: columns.right != .hidden,
            rightName: columns.rightContent == .canvas ? "the mod canvas" : "the inspector",
            onToggleInspector: { model.toggleInspector(columns) },
            onDismissError: { model.dismissError() },
            onOpenSettings: { model.openSettings($0) })
    }
}
