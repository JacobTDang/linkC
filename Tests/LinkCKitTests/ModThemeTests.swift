import XCTest
@testable import LinkCKit

/// What `$.theme.define` accepts, checked without any JavaScript: the parser the capability calls, and the
/// choice of which theme applies.
@MainActor
final class ModThemeTests: XCTestCase {
    private let mod = ModID(scope: .user, name: "dusk")

    private let colors: [String: String] = [
        "background": "#0f1419", "raised": "#1a2129", "hover": "#212a33", "hairline": "#26303a",
        "textPrimary": "#e6e1cf", "textSecondary": "#a6a28c", "textTertiary": "#5c6773",
        "focus": "#59c2ff", "attention": "#ff8f40", "working": "#e6b450", "success": "#aad94c", "error": "#f07178",
    ]

    private func spec(
        name: JSONValue? = .string("Solarized dusk"), palette: [String: String]? = nil, glyphs: [String: JSONValue]? = nil,
        extra: [String: JSONValue] = [:]
    ) -> JSONValue {
        var fields = extra
        if let name { fields["name"] = name }
        fields["palette"] = .object((palette ?? colors).mapValues(JSONValue.string))
        if let glyphs { fields["glyphs"] = .object(glyphs) }
        return .object(fields)
    }

    private func refusal(_ value: JSONValue, file: StaticString = #filePath, line: UInt = #line) -> String? {
        do {
            _ = try ModTheme.parse(value, mod: mod)
            XCTFail("the spec was accepted", file: file, line: line)
            return nil
        } catch let failure as ModFailure {
            return failure.message
        } catch {
            XCTFail("a \(type(of: error)) was thrown, not a ModFailure", file: file, line: line)
            return nil
        }
    }

    // MARK: - A good theme

    func testAFullSpecParses() throws {
        let theme = try ModTheme.parse(
            spec(glyphs: ["working": .string("▶"), "idle": .string("·"), "needsYou": .string("!"), "shell": .string(">")]), mod: mod)
        XCTAssertEqual(theme.mod, mod)
        XCTAssertEqual(theme.name, "Solarized dusk")
        XCTAssertEqual(theme.id, "dusk/Solarized dusk")
        XCTAssertEqual(theme.palette.background, ModColor(r: 0x0f, g: 0x14, b: 0x19))
        XCTAssertEqual(theme.palette.raised, ModColor(r: 0x1a, g: 0x21, b: 0x29))
        XCTAssertEqual(theme.palette.hover, ModColor(r: 0x21, g: 0x2a, b: 0x33))
        XCTAssertEqual(theme.palette.hairline, ModColor(r: 0x26, g: 0x30, b: 0x3a))
        XCTAssertEqual(theme.palette.textPrimary, ModColor(r: 0xe6, g: 0xe1, b: 0xcf))
        XCTAssertEqual(theme.palette.textSecondary, ModColor(r: 0xa6, g: 0xa2, b: 0x8c))
        XCTAssertEqual(theme.palette.textTertiary, ModColor(r: 0x5c, g: 0x67, b: 0x73))
        XCTAssertEqual(theme.palette.focus, ModColor(r: 0x59, g: 0xc2, b: 0xff))
        XCTAssertEqual(theme.palette.attention, ModColor(r: 0xff, g: 0x8f, b: 0x40))
        XCTAssertEqual(theme.palette.working, ModColor(r: 0xe6, g: 0xb4, b: 0x50))
        XCTAssertEqual(theme.palette.success, ModColor(r: 0xaa, g: 0xd9, b: 0x4c))
        XCTAssertEqual(theme.palette.error, ModColor(r: 0xf0, g: 0x71, b: 0x78))
        XCTAssertEqual(theme.glyphs, ModThemeGlyphs(working: "▶", idle: "·", needsYou: "!", shell: ">"))
    }

    func testGlyphsAreOptionalAndEachKeyToo() throws {
        XCTAssertEqual(try ModTheme.parse(spec(), mod: mod).glyphs, ModThemeGlyphs())
        let some = try ModTheme.parse(spec(glyphs: ["shell": .string("%")]), mod: mod)
        XCTAssertEqual(some.glyphs, ModThemeGlyphs(shell: "%"))
        XCTAssertEqual(try ModTheme.parse(spec(glyphs: [:]), mod: mod).glyphs, ModThemeGlyphs())
    }

    func testHexIsReadInEitherCase() throws {
        var palette = colors
        palette["focus"] = "#59C2FF"
        palette["error"] = "#F07178"
        let theme = try ModTheme.parse(spec(palette: palette), mod: mod)
        XCTAssertEqual(theme.palette.focus, ModColor(r: 0x59, g: 0xc2, b: 0xff))
        XCTAssertEqual(theme.palette.error, ModColor(r: 0xf0, g: 0x71, b: 0x78))
        XCTAssertEqual(ModColor(r: 0x59, g: 0xc2, b: 0xff).hex, "#59c2ff")
    }

    func testANarrowGlyphIsAccepted() throws {
        for text in ["▶", "·", "!", ">", "✓", "▶\u{FE0E}"] {
            let theme = try ModTheme.parse(spec(glyphs: ["idle": .string(text)]), mod: mod)
            XCTAssertEqual(theme.glyphs.idle.map(String.init), text, "\(text.debugDescription)")
        }
    }

    func testTheNameIsMadeOneLineAndKeptShort() throws {
        let theme = try ModTheme.parse(spec(name: .string("  Dusk \n  theme\t")), mod: mod)
        XCTAssertEqual(theme.name, "Dusk theme")
        let long = try ModTheme.parse(spec(name: .string(String(repeating: "a", count: 200))), mod: mod)
        XCTAssertEqual(long.name.count, ModRuntime.titleLimit)
        XCTAssertTrue(long.name.hasSuffix("…"))
    }

    // MARK: - Refusals

    func testEveryPaletteKeyIsRequired() {
        for key in colors.keys.sorted() {
            var palette = colors
            palette[key] = nil
            XCTAssertEqual(refusal(spec(palette: palette)), #"$.theme.define: palette is missing "\#(key)""#, key)
        }
    }

    func testAnUnknownPaletteKeyIsRefused() {
        var palette = colors
        palette["bg"] = "#000000"
        XCTAssertEqual(refusal(spec(palette: palette)), #"$.theme.define: unknown palette key "bg""#)
        palette["background"] = nil
        XCTAssertEqual(refusal(spec(palette: palette)), #"$.theme.define: unknown palette key "bg""#)
    }

    func testABadColorNamesItsKey() {
        let bad = ["#fff", "#12345", "#1234567", "123456", "#12345g", "red", "", " #123456", "#+23456", "#ｆ23456", "rgb(1,2,3)", "#1234５6"]
        for text in bad {
            var palette = colors
            palette["focus"] = text
            XCTAssertEqual(refusal(spec(palette: palette)), ##"$.theme.define: palette.focus must be "#rrggbb""##, "\(text)")
        }
    }

    func testAColorThatIsNotAStringIsRefused() {
        var fields: [String: JSONValue] = ["name": .string("x")]
        var palette = colors.mapValues(JSONValue.string)
        palette["error"] = .int(0xff0000)
        fields["palette"] = .object(palette)
        XCTAssertEqual(refusal(.object(fields)), ##"$.theme.define: palette.error must be "#rrggbb""##)
    }

    func testAGlyphMustBeOneNonBlankNarrowCharacter() {
        let wide = [
            "👍", "👍🏽", "😀", "👨\u{200D}👩\u{200D}👧", "🇯🇵", "▶\u{FE0F}", "e\u{301}",
        ]
        for text in ["", "ab", "▶▶", " ", "\t", "\n", "\r\n", "a ", "\u{200B}", "\u{7}"] + wide {
            XCTAssertEqual(
                refusal(spec(glyphs: ["idle": .string(text)])), "$.theme.define: glyphs.idle must be one narrow character",
                "\(text.debugDescription)")
        }
        XCTAssertEqual(refusal(spec(glyphs: ["working": .int(1)])), "$.theme.define: glyphs.working must be one narrow character")
        XCTAssertEqual(refusal(spec(glyphs: ["needsYou": .null])), "$.theme.define: glyphs.needsYou must be one narrow character")
        XCTAssertEqual(refusal(spec(glyphs: ["shell": .string("👍")])), "$.theme.define: glyphs.shell must be one narrow character")
    }

    func testAnUnknownGlyphKeyIsRefused() {
        XCTAssertEqual(refusal(spec(glyphs: ["limited": .string("!")])), #"$.theme.define: unknown glyph "limited""#)
    }

    func testGlyphsMustBeAnObject() {
        XCTAssertEqual(refusal(spec(extra: ["glyphs": .string("▶")])), "$.theme.define: glyphs must be an object")
    }

    func testANameIsNeeded() {
        for name in [nil, .string(""), .string("  \n "), .string("\u{200B}"), .int(5), .null] as [JSONValue?] {
            XCTAssertEqual(refusal(spec(name: name)), "$.theme.define needs a name", "\(String(describing: name))")
        }
    }

    func testANameMayNotHoldASlash() {
        XCTAssertEqual(refusal(spec(name: .string("night/day"))), #"$.theme.define: the name must not contain "/""#)
    }

    func testAPaletteIsNeeded() {
        XCTAssertEqual(refusal(.object(["name": .string("x")])), "$.theme.define needs a palette")
        XCTAssertEqual(refusal(.object(["name": .string("x"), "palette": .string("dark")])), "$.theme.define needs a palette")
        XCTAssertEqual(refusal(.object(["name": .string("x"), "palette": .array([])])), "$.theme.define needs a palette")
    }

    func testTheSpecMustBeAnObjectWithKnownFields() {
        XCTAssertEqual(refusal(.string("dark")), "$.theme.define needs an object")
        XCTAssertEqual(refusal(.array([])), "$.theme.define needs an object")
        XCTAssertEqual(
            refusal(spec(extra: ["colors": .object([:])])),
            #"$.theme.define has no field "colors" (it has the fields name, palette, glyphs)"#)
    }

    // MARK: - Light or dark

    private func palette(background: ModColor) -> ModThemePalette {
        let other = ModColor(r: 0x80, g: 0x80, b: 0x80)
        return ModThemePalette(
            background: background, raised: other, hover: other, hairline: other, textPrimary: other, textSecondary: other,
            textTertiary: other, focus: other, attention: other, working: other, success: other, error: other)
    }

    func testRelativeLuminanceRunsFromBlackToWhite() {
        XCTAssertEqual(ModColor(r: 0, g: 0, b: 0).relativeLuminance, 0, accuracy: 1e-9)
        XCTAssertEqual(ModColor(r: 255, g: 255, b: 255).relativeLuminance, 1, accuracy: 1e-9)
        XCTAssertEqual(ModColor(r: 255, g: 0, b: 0).relativeLuminance, 0.2126, accuracy: 1e-9)
        XCTAssertEqual(ModColor(r: 0, g: 255, b: 0).relativeLuminance, 0.7152, accuracy: 1e-9)
        XCTAssertEqual(ModColor(r: 0, g: 0, b: 255).relativeLuminance, 0.0722, accuracy: 1e-9)
    }

    func testADarkBackgroundMakesADarkTheme() {
        XCTAssertTrue(palette(background: ModColor(r: 0, g: 0, b: 0)).isDark)
        XCTAssertTrue(palette(background: ModColor(r: 11, g: 11, b: 12)).isDark)
        XCTAssertTrue(palette(background: ModColor(r: 0x0f, g: 0x14, b: 0x19)).isDark)
        XCTAssertTrue(palette(background: ModColor(r: 0x66, g: 0x66, b: 0x66)).isDark)
    }

    func testALightBackgroundMakesALightTheme() {
        XCTAssertFalse(palette(background: ModColor(r: 255, g: 255, b: 255)).isDark)
        XCTAssertFalse(palette(background: ModColor(r: 0xfd, g: 0xf6, b: 0xe3)).isDark)
        XCTAssertFalse(palette(background: ModColor(r: 0xe0, g: 0xe0, b: 0xe0)).isDark)
        // Light grays and mid gray read better with dark text, so they take light window chrome.
        XCTAssertFalse(palette(background: ModColor(r: 0xbb, g: 0xbb, b: 0xbb)).isDark)
        XCTAssertFalse(palette(background: ModColor(r: 0x80, g: 0x80, b: 0x80)).isDark)
    }

    func testTheLineBetweenDarkAndLightIsWhereBlackAndWhiteTextContrastEqually() {
        // 117 is the last gray under the WCAG midpoint (relative luminance ~0.179), 118 the first at or above it.
        XCTAssertTrue(palette(background: ModColor(r: 117, g: 117, b: 117)).isDark)
        XCTAssertFalse(palette(background: ModColor(r: 118, g: 118, b: 118)).isDark)
    }

    func testOnlyTheBackgroundDecidesLightOrDark() {
        let light = ModColor(r: 255, g: 255, b: 255)
        let dark = ModColor(r: 0, g: 0, b: 0)
        let lightInk = ModThemePalette(
            background: dark, raised: light, hover: light, hairline: light, textPrimary: light, textSecondary: light,
            textTertiary: light, focus: light, attention: light, working: light, success: light, error: light)
        XCTAssertTrue(lightInk.isDark)
        let darkInk = ModThemePalette(
            background: light, raised: dark, hover: dark, hairline: dark, textPrimary: dark, textSecondary: dark,
            textTertiary: dark, focus: dark, attention: dark, working: dark, success: dark, error: dark)
        XCTAssertFalse(darkInk.isDark)
    }

    // MARK: - Which theme applies

    private func theme(_ modName: String, _ name: String) throws -> ModTheme {
        try ModTheme.parse(spec(name: .string(name)), mod: ModID(scope: .user, name: modName))
    }

    func testNothingSelectedIsTheBuiltInTheme() throws {
        XCTAssertEqual(ThemeChoice.resolve(selected: nil, themes: []), .builtIn)
        XCTAssertEqual(ThemeChoice.resolve(selected: nil, themes: [try theme("dusk", "Dusk")]), .builtIn)
    }

    func testAKnownIdIsThatTheme() throws {
        let dusk = try theme("dusk", "Dusk")
        let dawn = try theme("dusk", "Dawn")
        XCTAssertEqual(ThemeChoice.resolve(selected: "dusk/Dawn", themes: [dusk, dawn]), .mod(dawn))
    }

    func testAnUnknownIdIsUnavailable() throws {
        XCTAssertEqual(ThemeChoice.resolve(selected: "gone/Night", themes: [try theme("dusk", "Dusk")]), .unavailable("gone/Night"))
        XCTAssertEqual(ThemeChoice.resolve(selected: "dusk/Dusk", themes: []), .unavailable("dusk/Dusk"))
    }

    func testTheChoiceSaysWhichThemeItDraws() throws {
        let dusk = try theme("dusk", "Dusk")
        XCTAssertNil(ThemeChoice.builtIn.theme)
        XCTAssertNil(ThemeChoice.unavailable("x/y").theme)
        XCTAssertEqual(ThemeChoice.mod(dusk).theme, dusk)
    }
}
