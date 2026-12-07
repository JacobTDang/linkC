import AppKit

/// A mod command's shortcut, written "opt+shift+p". It fires only while a linkC window has the keyboard.
public struct ModShortcut: Hashable, Sendable {
    public enum Modifier: Hashable, Sendable, CaseIterable {
        case control, option, shift, command

        var flag: NSEvent.ModifierFlags {
            switch self {
            case .control: return .control
            case .option: return .option
            case .shift: return .shift
            case .command: return .command
            }
        }

        var symbol: String {
            switch self {
            case .control: return "⌃"
            case .option: return "⌥"
            case .shift: return "⇧"
            case .command: return "⌘"
            }
        }
    }

    public let modifiers: Set<Modifier>
    /// The key's virtual code: matched by position, so it works on any layout, and with ⌥ held (which
    /// changes the character a key types).
    public let keyCode: UInt16
    private let keyLabel: String

    /// The shortcut as a menu draws it: "⌥⇧P".
    public var label: String {
        Modifier.allCases.filter(modifiers.contains).map(\.symbol).joined() + keyLabel
    }

    private init(modifiers: Set<Modifier>, keyCode: UInt16, keyLabel: String) {
        self.modifiers = modifiers
        self.keyCode = keyCode
        self.keyLabel = keyLabel
    }

    public static func == (lhs: ModShortcut, rhs: ModShortcut) -> Bool {
        lhs.modifiers == rhs.modifiers && lhs.keyCode == rhs.keyCode
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(modifiers)
        hasher.combine(keyCode)
    }

    /// Exactly these of the four modifiers and this key. Caps Lock and Fn are in an event's flags too and
    /// must not stop a shortcut.
    public func matches(modifiers held: NSEvent.ModifierFlags, keyCode code: UInt16) -> Bool {
        let relevant = held.intersection([.command, .shift, .option, .control])
        return code == keyCode && relevant == modifiers.reduce(into: NSEvent.ModifierFlags()) { $0.insert($1.flag) }
    }

    // MARK: - Parsing

    private static let modifierNames: [String: Modifier] = [
        "cmd": .command, "command": .command, "ctrl": .control, "control": .control,
        "opt": .option, "option": .option, "alt": .option, "shift": .shift,
    ]

    /// US ANSI virtual key codes (`kVK_ANSI_*`), and the keys that have names.
    private static let keys: [String: (code: UInt16, label: String)] = {
        var keys: [String: (UInt16, String)] = [:]
        let letters: [(String, UInt16)] = [
            ("a", 0), ("s", 1), ("d", 2), ("f", 3), ("h", 4), ("g", 5), ("z", 6), ("x", 7), ("c", 8), ("v", 9),
            ("b", 11), ("q", 12), ("w", 13), ("e", 14), ("r", 15), ("y", 16), ("t", 17), ("o", 31), ("u", 32),
            ("i", 34), ("p", 35), ("l", 37), ("j", 38), ("k", 40), ("n", 45), ("m", 46),
        ]
        for (name, code) in letters { keys[name] = (code, name.uppercased()) }
        let digits: [(String, UInt16)] = [
            ("1", 18), ("2", 19), ("3", 20), ("4", 21), ("5", 23), ("6", 22), ("7", 26), ("8", 28), ("9", 25), ("0", 29),
        ]
        for (name, code) in digits { keys[name] = (code, name) }
        let functionKeys: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (index, code) in functionKeys.enumerated() { keys["f\(index + 1)"] = (code, "F\(index + 1)") }
        keys["space"] = (49, "Space")
        keys["return"] = (36, "↩")
        keys["tab"] = (48, "⇥")
        keys["escape"] = (53, "⎋")
        keys[","] = (43, ",")
        return keys
    }()

    /// Reads "opt+shift+p". A shortcut needs ⌘, ⌃ or ⌥: with ⇧ alone, or none, it would take ordinary typing.
    public static func parse(_ text: String) throws -> ModShortcut {
        func refuse(_ message: String) -> ModFailure { ModFailure(message: message) }
        var modifiers: Set<Modifier> = []
        var key: (code: UInt16, label: String)?
        for part in text.split(separator: "+", omittingEmptySubsequences: false).map({ $0.lowercased() }) {
            if part.isEmpty { continue }
            if let modifier = modifierNames[part] {
                modifiers.insert(modifier)
            } else if let found = keys[part] {
                guard key == nil else { throw refuse(#"shortcut "\#(text)" has more than one key"#) }
                key = found
            } else {
                throw refuse(#"shortcut "\#(text)": unknown key "\#(part)""#)
            }
        }
        guard let key else { throw refuse(#"shortcut "\#(text)" has no key"#) }
        guard !modifiers.isDisjoint(with: [.command, .control, .option]) else {
            throw refuse(#"shortcut "\#(text)" needs ⌘, ⌃ or ⌥ as well"#)
        }
        return ModShortcut(modifiers: modifiers, keyCode: key.code, keyLabel: key.label)
    }

    // MARK: - Taken

    /// What linkC and macOS already do with a modified key: a mod may not shadow any of it.
    public static let builtIn = Set(takenNames.compactMap { try? parse($0) })

    static let takenNames = [
        // linkC: the prompt block, the tabs, the project list, closing a window.
        "cmd+k", "cmd+1", "cmd+2", "cmd+3", "cmd+4", "cmd+5", "cmd+6", "cmd+7", "cmd+8", "cmd+9",
        "ctrl+tab", "opt+e", "cmd+w", "cmd+z", "cmd+shift+z",
        // The global shortcuts Settings offers for showing the panel.
        "opt+space", "ctrl+opt+space", "cmd+shift+l", "cmd+opt+c",
        // The system's.
        "cmd+q", "cmd+h", "cmd+m", "cmd+,", "cmd+space", "cmd+tab", "cmd+c", "cmd+v", "cmd+x", "cmd+a",
    ]
}
