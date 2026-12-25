import AppKit

/// A key pressed while nothing in the window has the keyboard: a button or a field that had it went away, or a click
/// landed beside everything. With a terminal in that window, what is typed is meant for it.
@MainActor
public enum LostKeys {
    /// Gives the first of `terminals` that is in the key's window the keyboard, before the key is delivered. A ⌘ key
    /// is a menu's, and a window where something has the keyboard is left alone.
    public static func reclaim(_ event: NSEvent, in window: NSWindow?, for terminals: [NSView]) {
        guard let window, window.firstResponder === window, !event.modifierFlags.contains(.command),
              let terminal = terminals.first(where: { $0.window === window }) else { return }
        window.makeFirstResponder(terminal)
    }
}
