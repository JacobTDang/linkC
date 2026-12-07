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
