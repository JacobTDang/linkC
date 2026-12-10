import Foundation

/// What has the keyboard, as the hint bar's badge names it.
public enum FocusBadge: String, Equatable, Sendable, CaseIterable {
    case term = "TERM"
    case prompt = "PROMPT"
    case board = "BOARD"
    case screen = "SCREEN"

    /// The prompt field outranks everything; a screen outranks the Board; with no project open there is
    /// no tab strip, so nothing to hint but the screen.
    public static func of(promptFocused: Bool, screenOpen: Bool, boardShowing: Bool, hasProject: Bool) -> FocusBadge {
        if promptFocused { return .prompt }
        if screenOpen || !hasProject { return .screen }
        if boardShowing { return .board }
        return .term
    }
}

/// One key hint: the keys as drawn, what they do, and a press that performs it through linkC's key maps
/// (nil for the prompt field's own keys, which the field handles).
public struct KeyHint: Equatable, Sendable, Identifiable {
    public var id: String { keys }
    public let keys: String
    public let label: String
    public let press: KeyPress?

    public init(keys: String, label: String, press: KeyPress?) {
        self.keys = keys
        self.label = label
        self.press = press
    }

    /// Characters the hint takes on the bar.
    var width: Int { keys.count + 1 + label.count }
}

/// The hints for each badge. Only shortcuts linkC handles there; Esc only where linkC owns it.
public enum KeyHints {
    public static func hints(for badge: FocusBadge) -> [KeyHint] {
        switch badge {
        case .term:
            return [
                KeyHint(keys: "⌘K", label: "prompt", press: KeyPress(.character("k"), command: true)),
                KeyHint(keys: "⌘1-9", label: "tabs", press: KeyPress(.character("1"), command: true)),
                KeyHint(keys: "⌃Tab", label: "next tab", press: KeyPress(.tab, control: true)),
            ]
        case .prompt:
            return [
                KeyHint(keys: "enter", label: "open", press: nil),
                KeyHint(keys: "tab", label: "next agent", press: nil),
                KeyHint(keys: "⇧tab", label: "previous", press: nil),
                KeyHint(keys: "esc", label: "clear", press: nil),
            ]
        case .board:
            return [
                KeyHint(keys: "v", label: "select", press: KeyPress(.character("v"))),
                KeyHint(keys: "c", label: "component", press: KeyPress(.character("c"))),
                KeyHint(keys: "a", label: "arrow", press: KeyPress(.character("a"))),
                KeyHint(keys: "n", label: "note", press: KeyPress(.character("n"))),
                KeyHint(keys: "⇧1", label: "fit", press: KeyPress(.character("1"), shift: true)),
                KeyHint(keys: "⌘Z", label: "undo", press: KeyPress(.character("z"), command: true)),
                KeyHint(keys: "⌘1-9", label: "tabs", press: KeyPress(.character("1"), command: true)),
            ]
        case .screen:
            return []
        }
    }

    /// The character cells all of `hints` take, two cells apart: the room the bar gives them before anything
    /// else that is not built in.
    public static func columns(_ hints: [KeyHint]) -> Int {
        hints.map(\.width).reduce(0, +) + 2 * max(hints.count - 1, 0)
    }

    /// The leading hints that fit in `columns` character cells, two cells apart.
    public static func fitting(_ hints: [KeyHint], columns: Int) -> [KeyHint] {
        var used = 0
        var kept: [KeyHint] = []
        for hint in hints {
            let next = used + (kept.isEmpty ? 0 : 2) + hint.width
            guard next <= columns else { break }
            kept.append(hint)
            used = next
        }
        return kept
    }
}
