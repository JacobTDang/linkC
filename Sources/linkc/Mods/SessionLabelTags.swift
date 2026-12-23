import LinkCKit
import SwiftUI

/// A short tag on a session's row in the project tree, the way the `orch` tag is drawn: small mono text in
/// the tag's colour.
struct SessionRowTag: View {
    let text: String
    let color: Color
    let help: String

    var body: some View {
        Text(text)
            .font(Theme.mono(Theme.smallSize))
            .foregroundStyle(color)
            .lineLimit(1)
            .fixedSize()
            .help(help)
    }
}

/// The labels mods put on a session (`$.session.label`), beside the tag of its role: at most
/// `ModSessionLabel.rowLimit`, then `+n` for the rest.
struct SessionLabelTags: View {
    let labels: [ModSessionLabel]

    var body: some View {
        let shown = ModSessionLabel.shown(labels)
        ForEach(Array(shown.visible.enumerated()), id: \.offset) { _, label in
            SessionRowTag(text: label.badge.text, color: label.badge.drawColor, help: "Labelled \(label.badge.text) by mod \(label.mod.name)")
        }
        if shown.more > 0 {
            let rest = labels.dropFirst(shown.visible.count).map { "\($0.badge.text) (mod \($0.mod.name))" }
            SessionRowTag(text: "+\(shown.more)", color: Theme.textTertiary, help: rest.joined(separator: ", "))
        }
    }
}
