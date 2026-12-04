import AppKit

/// ⌥E: shows and hides the left column's project list, as its `«` button and the tab row's `»` do.
/// The rules are here; `ProjectListKey` in the app is a thin local key monitor over them.
public enum ProjectListShortcut {
    /// How the shortcut reads in a button's help text.
    public static let label = "⌥E"

    /// The help text of the `«` that folds the column and of the `»` that brings it back.
    public static let hideHelp = "Hide the project list (\(label))"
    public static let showHelp = "Show the project list (\(label))"

    /// The E key's code (`kVK_ANSI_E`). The key is matched by position, not by the character it types, so it
    /// works on any layout; with ⌥ held that character is the ´ dead key, not an "e".
    public static let keyCode: UInt16 = 14

    /// ⌥ and no other of the four modifiers on the E key: Caps Lock and Fn are in the event's flags too, and
    /// must not stop the shortcut. ⌥⇧E, ⌘⌥E and ⌃⌥E belong to whoever else takes them.
    public static func matches(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> Bool {
        keyCode == Self.keyCode && modifiers.intersection([.command, .shift, .option, .control]) == .option
    }

    /// The fold the key sets: the new value of `leftColumnCollapsed`, or nil to leave the key alone (and so
    /// not swallow it). It does nothing where the column cannot fold (`canFold` is the app's
    /// `leftColumnCanFold`), in a narrow panel (`stacked`), where the tree fills the panel and nothing
    /// folds, and while a text field or editor or a web page linkC hosts has the keyboard, which would type
    /// the ´ with it. A terminal pane does not keep it: the key toggles there.
    public static func collapsedAfter(collapsed: Bool, canFold: Bool, stacked: Bool, focus: KeyFocus) -> Bool? {
        guard canFold, !stacked, focus != .text, focus != .embedded else { return nil }
        return !collapsed
    }
}
