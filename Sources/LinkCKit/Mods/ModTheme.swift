import Foundation

/// A color a theme gives, 8 bits a channel: what `"#rrggbb"` says.
public struct ModColor: Equatable, Sendable {
    public let r: UInt8
    public let g: UInt8
    public let b: UInt8

    public init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r
        self.g = g
        self.b = b
    }

    /// `"#rrggbb"` in either case, and nothing else: exactly seven characters, a `#` and six hex digits.
    static func parse(_ text: String) -> ModColor? {
        let bytes = Array(text.utf8)
        guard bytes.count == 7, bytes[0] == UInt8(ascii: "#") else { return nil }
        var digits: [UInt8] = []
        for byte in bytes.dropFirst() {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"): digits.append(byte - UInt8(ascii: "0"))
            case UInt8(ascii: "a")...UInt8(ascii: "f"): digits.append(byte - UInt8(ascii: "a") + 10)
            case UInt8(ascii: "A")...UInt8(ascii: "F"): digits.append(byte - UInt8(ascii: "A") + 10)
            default: return nil
            }
        }
        return ModColor(r: digits[0] << 4 | digits[1], g: digits[2] << 4 | digits[3], b: digits[4] << 4 | digits[5])
    }

    /// `"#rrggbb"`, in lowercase.
    public var hex: String { String(format: "#%02x%02x%02x", r, g, b) }

    /// The color's relative luminance, from 0 (black) to 1 (white): the weighted sum of its channels once each
    /// is made linear (the sRGB definition WCAG uses).
    public var relativeLuminance: Double {
        func linear(_ channel: UInt8) -> Double {
            let value = Double(channel) / 255
            return value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }
}

/// The twelve colors of a theme. Every one is required: a theme that leaves one out would draw it in a color
/// the mod never saw.
public struct ModThemePalette: Equatable, Sendable {
    public let background: ModColor
    public let raised: ModColor
    public let hover: ModColor
    public let hairline: ModColor
    public let textPrimary: ModColor
    public let textSecondary: ModColor
    public let textTertiary: ModColor
    public let focus: ModColor
    public let attention: ModColor
    public let working: ModColor
    public let success: ModColor
    public let error: ModColor

    public init(
        background: ModColor, raised: ModColor, hover: ModColor, hairline: ModColor,
        textPrimary: ModColor, textSecondary: ModColor, textTertiary: ModColor,
        focus: ModColor, attention: ModColor, working: ModColor, success: ModColor, error: ModColor
    ) {
        self.background = background
        self.raised = raised
        self.hover = hover
        self.hairline = hairline
        self.textPrimary = textPrimary
        self.textSecondary = textSecondary
        self.textTertiary = textTertiary
        self.focus = focus
        self.attention = attention
        self.working = working
        self.success = success
        self.error = error
    }

    /// Whether windows drawn on this palette's background are dark: white text contrasts with it better than
    /// black (WCAG), which is a relative luminance under about 0.179. The system draws the controls and the title
    /// bar of a window to match.
    public var isDark: Bool { background.relativeLuminance < Self.darkLuminance }

    /// The relative luminance at which black and white text contrast equally: sqrt(1.05 × 0.05) − 0.05.
    static let darkLuminance = (1.05 * 0.05).squareRoot() - 0.05

    /// The keys of `palette`, in the order the spec lists them.
    static let keys = [
        "background", "raised", "hover", "hairline", "textPrimary", "textSecondary", "textTertiary",
        "focus", "attention", "working", "success", "error",
    ]
}

/// The glyphs a theme draws a status with instead of linkC's own. Each is optional, and when given is one
/// character that shows and takes one cell.
public struct ModThemeGlyphs: Equatable, Sendable {
    public let working: Character?
    public let idle: Character?
    public let needsYou: Character?
    public let shell: Character?

    public init(working: Character? = nil, idle: Character? = nil, needsYou: Character? = nil, shell: Character? = nil) {
        self.working = working
        self.idle = idle
        self.needsYou = needsYou
        self.shell = shell
    }

    static let keys = ["working", "idle", "needsYou", "shell"]
}

/// A theme a mod defined with `$.theme.define`: a name, twelve colors and, if the mod wants, glyphs.
public struct ModTheme: Equatable, Sendable, Identifiable {
    public let mod: ModID
    public let name: String
    public let palette: ModThemePalette
    public let glyphs: ModThemeGlyphs

    public init(mod: ModID, name: String, palette: ModThemePalette, glyphs: ModThemeGlyphs = ModThemeGlyphs()) {
        self.mod = mod
        self.name = name
        self.palette = palette
        self.glyphs = glyphs
    }

    /// `"<mod name>/<theme name>"`: what the choice of a theme is saved as. Only user mods define themes, so the
    /// mod's name is unique, and a theme's name has no `/`.
    public var id: String { "\(mod.name)/\(name)" }

    /// Reads what `$.theme.define` was given. A mistake is a `ModFailure` that says which field and what it
    /// must be.
    static func parse(_ spec: JSONValue, mod: ModID) throws -> ModTheme {
        let call = "$.theme.define"
        guard case .object(let fields) = spec else { throw ModFailure(message: "\(call) needs an object") }
        let known = ["name", "palette", "glyphs"]
        if let stray = fields.keys.sorted().first(where: { !known.contains($0) }) {
            throw ModFailure(message: #"\#(call) has no field "\#(stray)" (it has the fields \#(known.joined(separator: ", ")))"#)
        }

        guard case .string(let raw)? = fields["name"] else { throw ModFailure(message: "\(call) needs a name") }
        let name = ModText.line(raw, limit: ModRuntime.titleLimit)
        guard !name.isEmpty else { throw ModFailure(message: "\(call) needs a name") }
        guard !name.contains("/") else { throw ModFailure(message: #"\#(call): the name must not contain "/""#) }

        guard case .object(let colors)? = fields["palette"] else { throw ModFailure(message: "\(call) needs a palette") }
        if let stray = colors.keys.sorted().first(where: { !ModThemePalette.keys.contains($0) }) {
            throw ModFailure(message: #"\#(call): unknown palette key "\#(stray)""#)
        }
        func color(_ key: String) throws -> ModColor {
            guard let value = colors[key] else { throw ModFailure(message: #"\#(call): palette is missing "\#(key)""#) }
            guard case .string(let text) = value, let parsed = ModColor.parse(text) else {
                throw ModFailure(message: ##"\##(call): palette.\##(key) must be "#rrggbb""##)
            }
            return parsed
        }
        // Every key is looked for before any is read, so a theme missing one says so whatever else is wrong.
        for key in ModThemePalette.keys where colors[key] == nil { _ = try color(key) }
        let palette = ModThemePalette(
            background: try color("background"), raised: try color("raised"), hover: try color("hover"), hairline: try color("hairline"),
            textPrimary: try color("textPrimary"), textSecondary: try color("textSecondary"), textTertiary: try color("textTertiary"),
            focus: try color("focus"), attention: try color("attention"), working: try color("working"),
            success: try color("success"), error: try color("error"))

        var glyphs = ModThemeGlyphs()
        if let value = fields["glyphs"] {
            guard case .object(let given) = value else { throw ModFailure(message: "\(call): glyphs must be an object") }
            if let stray = given.keys.sorted().first(where: { !ModThemeGlyphs.keys.contains($0) }) {
                throw ModFailure(message: #"\#(call): unknown glyph "\#(stray)""#)
            }
            func glyph(_ key: String) throws -> Character? {
                guard let value = given[key] else { return nil }
                guard case .string(let text) = value, text.count == 1, let character = text.first, character.shows, character.isNarrow else {
                    throw ModFailure(message: "\(call): glyphs.\(key) must be one narrow character")
                }
                return character
            }
            glyphs = ModThemeGlyphs(
                working: try glyph("working"), idle: try glyph("idle"), needsYou: try glyph("needsYou"), shell: try glyph("shell"))
        }
        return ModTheme(mod: mod, name: name, palette: palette, glyphs: glyphs)
    }
}

private extension Character {
    /// Whether the character draws something: not whitespace, and not made only of control or format
    /// characters (a zero-width space is one character that shows nothing).
    var shows: Bool {
        !isWhitespace && !unicodeScalars.allSatisfy { [.control, .format].contains($0.properties.generalCategory) }
    }

    /// Whether the character takes one cell: one scalar (apart from variation selectors) that is not drawn as
    /// an emoji. Combining marks, joiners and skin tones add scalars, a flag or a family is several, and
    /// an emoji is wide; U+FE0F asks for the emoji look of a scalar that has a plain one.
    var isNarrow: Bool {
        let scalars = unicodeScalars.filter { !$0.properties.isVariationSelector }
        guard scalars.count == 1, let scalar = scalars.first else { return false }
        return !scalar.properties.isEmojiPresentation && !unicodeScalars.contains("\u{FE0F}")
    }
}
