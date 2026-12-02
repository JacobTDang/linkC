import SwiftUI
import LinkCKit

/// A red `×` line under the tab row when concurrent agents claim overlapping files.
struct CollisionBanner: View {
    let collisions: [CollisionWarning]

    var body: some View {
        if let first = collisions.first {
            Text("× Collision: '\(first.conflictingFiles.first ?? "file")' also claimed by \(first.conflictingAgent.displayName)")
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.error)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 12)
                .padding(.vertical, 3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.errorWash)
        }
    }
}
