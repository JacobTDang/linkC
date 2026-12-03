import Foundation

/// A session's current action, while it is working or waiting on a permission. Any other state, or
/// no action to show, has none.
public struct ShownActivity: Equatable, Sendable {
    public let text: String

    public init?(activity: String?, state: SessionState) {
        let text = activity?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard Self.applies(to: state), !text.isEmpty else { return nil }
        self.text = text
    }

    /// Whether a session in `state` shows an action at all — so callers skip reading one otherwise.
    public static func applies(to state: SessionState) -> Bool {
        state == .working || state == .waitingPermission
    }
}
