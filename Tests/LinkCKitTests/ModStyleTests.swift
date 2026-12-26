import XCTest
@testable import LinkCKit

/// Tones and colours on elements, a row's or column's tone passed to its children, and the `Badge` element.
final class ModStyleTests: XCTestCase {
    private func decode(_ text: String, functions: Int = 0, inline: Bool = false) throws -> [ModElement] {
        let json = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        return try ModElement.decodeRender(json, functionCount: functions, firstAction: 0, inline: inline)
    }

    private func refusal(_ text: String, functions: Int = 0, inline: Bool = false) -> String {
        do {
            _ = try decode(text, functions: functions, inline: inline)
            XCTFail("decoded: \(text)")
            return ""
        } catch {
            return "\(error)"
        }
    }

    private let teal = ModColor(r: 0x2a, g: 0x9d, b: 0x8f)

    // MARK: - Tone

    func testMetersButtonsAndListItemsTakeATone() throws {
        let elements = try decode("""
        [
          {"type":"Meter","label":"a","value":0.5,"tone":"error"},
          {"type":"Button","title":"go","onClick":{"$fn":0},"tone":"success"},
          {"type":"List","items":[{"title":"one","tone":"attention"},{"title":"two"}]}
        ]
        """, functions: 1)
        XCTAssertEqual(elements, [
            .meter(label: "a", value: 0.5, detail: nil, tone: .error),
            .button(title: "go", action: ModActionID(raw: 0), tone: .success),
            .list([ModListItem(title: "one", tone: .attention), ModListItem(title: "two")]),
        ])
    }

    func testWorkingIsATone() throws {
        XCTAssertEqual(try decode(#"[{"type":"Text","text":"x","tone":"working"}]"#), [.text("x", tone: .working, bold: false)])
    }

    func testAnUnknownToneSaysTheTonesThereAre() {
        XCTAssertEqual(refusal(#"[{"type":"Meter","label":"a","value":0,"tone":"purple"}]"#),
                       "[0]: Meter tone must be one of primary, secondary, tertiary, attention, error, success, working")
        XCTAssertEqual(refusal(#"[{"type":"Row","children":[],"tone":4}]"#),
                       "[0]: Row tone must be one of primary, secondary, tertiary, attention, error, success, working")
        XCTAssertEqual(refusal(#"[{"type":"List","items":[{"title":"a","tone":"loud"}]}]"#),
                       "[0].items[0]: List tone must be one of primary, secondary, tertiary, attention, error, success, working")
    }

    // MARK: - Inheritance

    func testARowsOrColumnsToneReachesItsChildren() throws {
        let elements = try decode("""
        [{"type":"Column","tone":"error","children":[
          {"type":"Text","text":"a"},
          {"type":"Meter","label":"m","value":1},
          {"type":"Button","title":"b","onClick":{"$fn":0}},
          {"type":"List","items":[{"title":"i"}]},
          {"type":"Badge","text":"tag"},
          {"type":"Row","children":[{"type":"Text","text":"deep"}]}
        ]}]
        """, functions: 1)
        XCTAssertEqual(elements, [.column([
            .text("a", tone: .error, bold: false),
            .meter(label: "m", value: 1, detail: nil, tone: .error),
            .button(title: "b", action: ModActionID(raw: 0), tone: .error),
            .list([ModListItem(title: "i", tone: .error)]),
            .badge(ModBadge(text: "tag", tone: .error)),
            .row([.text("deep", tone: .error, bold: false)]),
        ])])
    }

    func testAChildsOwnToneWins() throws {
        let elements = try decode("""
        [{"type":"Column","tone":"error","children":[
          {"type":"Text","text":"a","tone":"success"},
          {"type":"Row","tone":"attention","children":[{"type":"Text","text":"b"},{"type":"Meter","label":"m","value":0,"tone":"working"}]},
          {"type":"List","items":[{"title":"i","tone":"tertiary"}]}
        ]}]
        """)
        XCTAssertEqual(elements, [.column([
            .text("a", tone: .success, bold: false),
            .row([.text("b", tone: .attention, bold: false), .meter(label: "m", value: 0, detail: nil, tone: .working)]),
            .list([ModListItem(title: "i", tone: .tertiary)]),
        ])])
    }

    func testWithNoToneAnywhereElementsKeepTheirOwnLook() throws {
        let elements = try decode(#"[{"type":"Row","children":[{"type":"Text","text":"a"},{"type":"Meter","label":"m","value":0}]}]"#)
        XCTAssertEqual(elements, [.row([.text("a", tone: .primary, bold: false), .meter(label: "m", value: 0, detail: nil, tone: nil)])])
    }

    // MARK: - Colour

    func testTextListItemsMetersButtonsAndBadgesTakeAColour() throws {
        let elements = try decode("""
        [
          {"type":"Text","text":"a","color":"#2a9d8f"},
          {"type":"Meter","label":"m","value":0.5,"color":"#2A9D8F"},
          {"type":"Button","title":"b","onClick":{"$fn":0},"color":"#2a9d8f"},
          {"type":"List","items":[{"title":"i","color":"#2a9d8f"}]},
          {"type":"Badge","text":"tag","color":"#2a9d8f"}
        ]
        """, functions: 1)
        XCTAssertEqual(elements, [
            .text("a", tone: .primary, bold: false, color: teal),
            .meter(label: "m", value: 0.5, detail: nil, color: teal),
            .button(title: "b", action: ModActionID(raw: 0), color: teal),
            .list([ModListItem(title: "i", color: teal)]),
            .badge(ModBadge(text: "tag", color: teal)),
        ])
    }

    func testAColourIsKeptBesideATone() throws {
        // The view draws the colour: it wins over the tone, the inherited one included.
        let elements = try decode(##"[{"type":"Column","tone":"error","children":[{"type":"Text","text":"a","color":"#2a9d8f"}]}]"##)
        XCTAssertEqual(elements, [.column([.text("a", tone: .error, bold: false, color: teal)])])
    }

    func testAColourIsSixHexDigitsOrAnError() {
        for bad in [#""red""#, "\"#fff\"", #""2a9d8f""#, "\"#2a9d8g\"", "\"#2a9d8f00\""] {
            XCTAssertEqual(refusal(##"[{"type":"Text","text":"a","color":\##(bad)}]"##),
                           ##"[0]: Text color must be "#RRGGBB", six hex digits, not \##(bad)"##, bad)
        }
        XCTAssertEqual(refusal(#"[{"type":"Meter","label":"m","value":0,"color":7}]"#),
                       ##"[0]: Meter color must be "#RRGGBB", a string"##)
        XCTAssertEqual(refusal(#"[{"type":"List","items":[{"title":"i","color":"blue"}]}]"#),
                       ##"[0].items[0]: List color must be "#RRGGBB", six hex digits, not "blue""##)
    }

    func testRowsAndColumnsHaveNoColour() {
        XCTAssertEqual(refusal(##"[{"type":"Row","children":[],"color":"#2a9d8f"}]"##),
                       #"[0]: Row has no field "color" (it has the fields children, tone)"#)
        XCTAssertEqual(refusal(#"[{"type":"List","items":[{"title":"a","size":3}]}]"#),
                       #"[0].items[0]: a list item has no field "size" (it has glyph, running, title, detail, tone, color, onClick)"#)
    }

    // MARK: - Badge

    func testABadgeIsOneShortLabel() throws {
        XCTAssertEqual(try decode(#"[{"type":"Badge","text":"tutor","tone":"success"}]"#), [.badge(ModBadge(text: "tutor", tone: .success))])
        XCTAssertEqual(try decode(#"[{"type":"Badge","text":"two\nlines"}]"#), [.badge(ModBadge(text: "two lines"))])
        let longest = String(repeating: "x", count: ModBadge.textLimit)
        XCTAssertEqual(try decode(#"[{"type":"Badge","text":"\#(longest)"}]"#), [.badge(ModBadge(text: longest))])
    }

    func testABadgeThatIsTooLongOrEmptyIsAnError() {
        let long = String(repeating: "x", count: ModBadge.textLimit + 1)
        XCTAssertEqual(refusal(#"[{"type":"Badge","text":"\#(long)"}]"#), "[0]: Badge text is 25 characters, over the 24 limit")
        XCTAssertEqual(refusal(#"[{"type":"Badge","text":"  "}]"#), "[0]: Badge text must not be empty")
        XCTAssertEqual(refusal(#"[{"type":"Badge"}]"#), "[0]: Badge needs text, a string")
        XCTAssertEqual(refusal(#"[{"type":"Badge","text":"a","bold":true}]"#),
                       #"[0]: Badge has no field "bold" (it has the fields text, tone, color)"#)
    }

    func testABadgeFitsTheBottomBar() throws {
        XCTAssertNoThrow(try decode(#"[{"type":"Badge","text":"a"},{"type":"Row","children":[{"type":"Badge","text":"b"}]}]"#, inline: true))
        XCTAssertEqual(refusal(#"[{"type":"Markdown","text":"a"}]"#, inline: true),
                       "[0]: a bar widget is one line: only Text, Meter, Button, Badge and Row of those")
    }
}
