import AppKit

/// ⌥Q starts and stops dictation, and Esc stops it. The rules are here; `DictationKey` in the app is a thin local
/// key monitor over them, and `DictationController` owns what a press does.
public enum DictationShortcut {
    /// How the shortcut reads in the hint bar and the docs.
    public static let label = "⌥Q"

    /// The Q key's code (`kVK_ANSI_Q`), matched by position so it works on any layout; with ⌥ held it types "œ".
    public static let keyCode: UInt16 = 12
    /// The Esc key's code (`kVK_Escape`).
    public static let escapeKeyCode: UInt16 = 53

    /// ⌥ and no other of the four modifiers on the Q key: Caps Lock and Fn are in the event's flags too and must
    /// not stop it. ⌘Q quits, and ⌘⌥Q, ⌃⌥Q and ⌥⇧Q belong to whoever else takes them.
    public static func matches(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> Bool {
        keyCode == Self.keyCode && modifiers.intersection([.command, .shift, .option, .control]) == .option
    }

    /// Esc with no modifier, the key that also stops a dictation that is listening.
    public static func isEscape(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> Bool {
        keyCode == escapeKeyCode && modifiers.intersection([.command, .shift, .option, .control]).isEmpty
    }

    /// Whether linkC takes a ⌥Q that arrives with the keyboard at `focus` while dictation is in `state`. Idle, a text
    /// field and a web page linkC hosts keep the key: the field types its "œ". Once dictation runs, ⌥Q is
    /// always the stop, wherever the keyboard has moved to.
    public static func takes(state: DictationController.State, focus: KeyFocus) -> Bool {
        state != .idle || (focus != .text && focus != .embedded)
    }
}
