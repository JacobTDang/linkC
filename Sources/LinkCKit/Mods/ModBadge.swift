import Foundation

/// One short label in a filled pill: what `$.ui.Badge` draws, and what `$.session.label` puts on a session's
/// row in the project tree. `color` wins over `tone`; with neither, the badge takes the secondary tone.
public struct ModBadge: Equatable, Sendable {
    /// The most characters a badge's text may have.
    public static let textLimit = 24

    public let text: String
    public let tone: ModTone?
    public let color: ModColor?

    public init(text: String, tone: ModTone? = nil, color: ModColor? = nil) {
        self.text = text
        self.tone = tone
        self.color = color
    }

    /// `raw` made one line, and refused when that is empty or longer than `textLimit`: a label is never cut,
    /// since a cut label may say something else. `owner` names what is wrong in the message (`Badge`).
    static func text(_ raw: String, owner: String) throws -> String {
        let line = ModText.line(raw, limit: Int.max)
        guard !line.isEmpty else { throw ModStyleError(message: "\(owner) text must not be empty") }
        guard line.count <= textLimit else {
            throw ModStyleError(message: "\(owner) text is \(line.count) characters, over the \(textLimit) limit")
        }
        return line
    }
}

/// The `tone` and `color` fields an element or a label may have, read with the errors a mod author needs.
enum ModStyleField {
    /// The tone `value` names; nil when the field is absent.
    static func tone(_ value: JSONValue?, owner: String) throws -> ModTone? {
        guard let value else { return nil }
        guard case .string(let name) = value, let tone = ModTone(rawValue: name) else {
            let names = ModTone.allCases.map(\.rawValue).joined(separator: ", ")
            throw ModStyleError(message: "\(owner) tone must be one of \(names)")
        }
        return tone
    }

    /// The colour `value` gives as `#RRGGBB`; nil when the field is absent. Anything else is an error.
    static func color(_ value: JSONValue?, owner: String) throws -> ModColor? {
        guard let value else { return nil }
        guard case .string(let text) = value else { throw ModStyleError(message: ##"\##(owner) color must be "#RRGGBB", a string"##) }
        guard let color = ModColor.parse(text) else {
            throw ModStyleError(message: ##"\##(owner) color must be "#RRGGBB", six hex digits, not "\##(ModText.line(text, limit: 40))""##)
        }
        return color
    }
}

/// A `tone` or `color` that is not one: the message, for the caller to say where.
struct ModStyleError: Error {
    let message: String
}
