import AppKit

/// ⌥H / ⌥J / ⌥K / ⌥L: vim-style navigation across open panels and the left column's project list.
/// ⌥W deletes/closes the current panel or session, and ⌥U undoes the last close.
public enum VimArrowShortcut {
    public enum Direction: Equatable, Sendable {
        case left
        case down
        case up
        case right
    }

    public enum PanelAction: Equatable, Sendable {
        case move(Direction)
        case delete
        case undo
    }

    /// Physical ANSI key codes for H, J, K, L so the shortcut works regardless of Option symbol output.
    public static func direction(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> Direction? {
        guard case .move(let dir) = action(modifiers: modifiers, keyCode: keyCode) else { return nil }
        return dir
    }

    /// Physical ANSI key codes for H, J, K, L, W (delete/close) and U (undo).
    public static func action(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> PanelAction? {
        guard modifiers.intersection([.command, .shift, .option, .control]) == .option else { return nil }
        switch keyCode {
        case 4: return .move(.left)   // kVK_ANSI_H
        case 38: return .move(.down)  // kVK_ANSI_J
        case 40: return .move(.up)    // kVK_ANSI_K
        case 37: return .move(.right) // kVK_ANSI_L
        case 13: return .delete       // kVK_ANSI_W
        case 32: return .undo         // kVK_ANSI_U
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
