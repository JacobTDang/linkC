import AppKit

/// ⌥H / ⌥J / ⌥K / ⌥L: vim-style navigation across open panels and the left column's project list.
public enum VimArrowShortcut {
    public enum Direction: Equatable, Sendable {
        case left
        case down
        case up
        case right
    }

    /// Physical ANSI key codes for H, J, K, L so the shortcut works regardless of Option symbol output.
    public static func direction(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> Direction? {
        guard modifiers.intersection([.command, .shift, .option, .control]) == .option else { return nil }
        switch keyCode {
        case 4: return .left    // kVK_ANSI_H
        case 38: return .down   // kVK_ANSI_J
        case 40: return .up     // kVK_ANSI_K
        case 37: return .right  // kVK_ANSI_L
        default: return nil
        }
    }

    /// Next or previous id in `ids` relative to `current`, wrapping at the ends.
    public static func nextID(in ids: [String], current: String?, forward: Bool) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else {
            return forward ? ids.first : ids.last
        }
        let step = forward ? 1 : ids.count - 1
        return ids[(index + step) % ids.count]
    }
}
