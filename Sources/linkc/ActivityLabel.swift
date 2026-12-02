import SwiftUI

/// A session's current action as plain text in the inherited color. No icon and no shimmer: in the TUI shell an activity line is plain dim text.
struct ActivityLabel: View {
    let text: String
    let isWorking: Bool
    var size: CGFloat = 11

    var body: some View {
        Text(text)
            .font(Theme.mono(size))
            .lineLimit(1)
            .truncationMode(.tail)
    }
}
