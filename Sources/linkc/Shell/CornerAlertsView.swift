import LinkCKit
import SwiftUI

/// linkC's alerts as cards that slide in at the panel's top right corner, under the system bar, over whatever is open.
/// Only the cards take clicks: the rest of the corner stays what it covers.
struct CornerAlertsView: View {
    static let width: CGFloat = 300
    private static let motion = Animation.easeOut(duration: AttentionBlock.slideDuration)

    let alerts: CornerAlerts
    /// What a session is called in the tree and its tab; nil for one linkC no longer has.
    var sessionTitle: (String) -> String? = { _ in nil }
    let onOpen: (LinkCAlert) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if !alerts.visible.isEmpty {
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(alerts.visible) { alert in
                    AlertCard(alert: alert, title: (alert.session?.id).flatMap(sessionTitle) ?? alert.title,
                              onOpen: { onOpen(alert) }, onDismiss: { alerts.dismiss(alert.id) })
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
                if alerts.hiddenCount > 0 {
                    Text("+\(alerts.hiddenCount) more")
                        .font(Theme.mono(Theme.smallSize))
                        .foregroundStyle(Theme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Theme.raised)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: Self.width, alignment: .trailing)
            .onHover { alerts.isHeld = $0 && !alerts.visible.isEmpty }
            .animation(Self.motion, value: alerts.visible)
            // A card that goes while the pointer is on it takes the hover's end with it.
            .onChange(of: alerts.visible.isEmpty) { _, isEmpty in if isEmpty { alerts.isHeld = false } }
            .padding(8)
        }
    }
}

/// One alert: a mark and an edge in its colour, whose it is, what it wants, and where it comes from. A click opens the
/// session, or puts away an alert about none.
private struct AlertCard: View {
    let alert: LinkCAlert
    let title: String
    let onOpen: () -> Void
    let onDismiss: () -> Void

    @State private var hovering = false

    private var color: Color {
        switch alert.tone {
        case .done: return Theme.ok
        case .needsYou: return Theme.attention
        case .failed: return Theme.error
        case .info: return Theme.ui
        }
    }

    private var glyph: String {
        switch alert.tone {
        case .done: return "✓"
        case .needsYou: return Theme.glyph(.needsYou)
        case .failed: return Theme.glyph(.error)
        case .info: return "◆"
        }
    }

    var body: some View {
        Button(action: onOpen) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(glyph).foregroundStyle(color).frame(width: Theme.cellWidth * 2.5, alignment: .leading)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title).fontWeight(.semibold).foregroundStyle(Theme.textPrimary)
                        .lineLimit(1).truncationMode(.tail)
                        .padding(.trailing, Theme.cellWidth * 2.5)   // the × beside it
                    Text(alert.body).foregroundStyle(alert.session == nil ? Theme.textSecondary : color)
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                    if let context = alert.context {
                        Text(context).font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textTertiary)
                            .lineLimit(1).truncationMode(.tail)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(Theme.mono())
            .multilineTextAlignment(.leading)
            .padding(.leading, 12)
            .padding(.trailing, 10)
            .padding(.vertical, 9)
            .background(hovering ? Theme.raisedHover : Theme.raised)
            .overlay(Rectangle().strokeBorder(color.opacity(hovering ? 0.55 : 0.3), lineWidth: 1))
            .overlay(alignment: .leading) { Rectangle().fill(color).frame(width: 3) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .overlay(alignment: .topTrailing) {
            TUITextButton(label: "×", tone: Theme.textTertiary, help: "Dismiss", action: onDismiss)
                .padding(6)
        }
        .compositingGroup()
        .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
        .onHover { hovering = $0 }
        .help(alert.session == nil ? "Dismiss" : "Open \(title)")
        .accessibilityElement(children: .combine)
        .accessibilityLabel([title, alert.body, alert.context].compactMap { $0 }.joined(separator: ", "))
    }
}
