import Foundation

/// Text a mod controls (a toast, an error message, a command's title) made fit for a one-line strip, an
/// alert and the log.
enum ModText {
    /// `text` on one line: every run of whitespace and control characters is one space, characters that
    /// format without showing (right-to-left overrides and isolates, zero-width characters, the byte-order
    /// mark) are removed, and past `limit` characters the line ends in "…" (so it is `limit` long).
    static func line(_ text: String, limit: Int) -> String {
        let spaced = text.unicodeScalars.compactMap { scalar -> Character? in
            if scalar.properties.generalCategory == .format { return nil }
            return scalar.properties.isWhitespace || scalar.properties.generalCategory == .control ? " " : Character(scalar)
        }
        let joined = String(spaced).split(separator: " ").joined(separator: " ")
        guard joined.count > limit else { return joined }
        return String(joined.prefix(limit - 1)) + "…"
    }
}

extension ModText {
    /// `text` that may span lines: line breaks stay, every other control character becomes a space, format
    /// characters are removed (as in `line`), and past `limit` characters the text ends in "…".
    static func block(_ text: String, limit: Int) -> String {
        let cleaned = text.unicodeScalars.compactMap { scalar -> Character? in
            if scalar.properties.generalCategory == .format { return nil }
            if scalar == "\n" || scalar == "\t" { return Character(scalar) }
            if scalar == "\r" { return nil }
            return scalar.properties.generalCategory == .control ? " " : Character(scalar)
        }
        let result = String(cleaned)
        guard result.count > limit else { return result }
        return String(result.prefix(limit - 1)) + "…"
    }
}
