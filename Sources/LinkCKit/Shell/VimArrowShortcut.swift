import AppKit

/// ⌥H / ⌥J / ⌥K / ⌥L mapped to Left / Down / Up / Right arrow keys, so vim-style movement works
/// both inside linkC's own UI and in terminals (including nvim).
public enum VimArrowShortcut {
    public enum Direction: Equatable, Sendable {
        case left
        case down
        case up
        case right

        /// AppKit virtual key code for the arrow key (`kVK_LeftArrow`..`kVK_UpArrow`).
        public var arrowKeyCode: UInt16 {
            switch self {
            case .left: return 123
            case .right: return 124
            case .down: return 125
            case .up: return 126
            }
        }

        /// AppKit function-key scalar string for the arrow key.
        public var character: String {
            let scalar: Int
            switch self {
            case .left: scalar = NSLeftArrowFunctionKey
            case .down: scalar = NSDownArrowFunctionKey
            case .up: scalar = NSUpArrowFunctionKey
            case .right: scalar = NSRightArrowFunctionKey
            }
            return String(UnicodeScalar(scalar)!)
        }
    }

    /// Physical ANSI key codes for H, J, K, L so the shortcut works regardless of Option dead-key output.
    public static func direction(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> Direction? {
        guard modifiers.intersection([.command, .control, .option]) == .option else { return nil }
        switch keyCode {
        case 4: return .left    // kVK_ANSI_H
        case 38: return .down   // kVK_ANSI_J
        case 40: return .up     // kVK_ANSI_K
        case 37: return .right  // kVK_ANSI_L
        default: return nil
        }
    }

    /// Strips `.option` so the target (terminal or text view) sees a plain arrow key (preserving `.shift`),
    /// and adds the standard arrow-key flags `.numericPad` and `.function`.
    public static func translatedModifiers(from modifiers: NSEvent.ModifierFlags) -> NSEvent.ModifierFlags {
        modifiers.subtracting(.option).union([.numericPad, .function])
    }
}
