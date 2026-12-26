import XCTest
@testable import LinkCKit

/// The element tree: what a render may return, and the errors for what it may not.
final class ModElementTests: XCTestCase {
    private func json(_ text: String) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
    }

    private func decode(_ text: String, functions: Int = 0, inline: Bool = false) throws -> [ModElement] {
        try ModElement.decodeRender(try json(text), functionCount: functions, firstAction: 10, inline: inline)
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

    func testEveryElementDecodes() throws {
        let elements = try decode("""
        [
          {"type":"Text","text":"hello","tone":"attention","bold":true},
          {"type":"Meter","label":"step","value":0.4,"detail":"2/5"},
          {"type":"List","items":[{"glyph":"●","title":"one","detail":"x","onClick":{"$fn":1}},{"title":"two"}]},
          {"type":"Image","path":"/tmp/a.png","maxHeight":8},
          {"type":"Markdown","text":"# hi"},
          {"type":"Row","children":[{"type":"Text","text":"a"},{"type":"Divider"}]},
          {"type":"Column","children":[{"type":"Button","title":"go","onClick":{"$fn":0}}]}
        ]
        """, functions: 2)
        XCTAssertEqual(elements, [
            .text("hello", tone: .attention, bold: true),
            .meter(label: "step", value: 0.4, detail: "2/5"),
            .list([ModListItem(glyph: "●", title: "one", detail: "x", action: ModActionID(raw: 11)), ModListItem(title: "two")]),
            .image(path: "/tmp/a.png", maxHeight: 8, source: .unloaded),
            .markdown("# hi"),
            .row([.text("a", tone: .primary, bold: false), .divider]),
            .column([.button(title: "go", action: ModActionID(raw: 10))]),
        ])
    }

    func testAnEmptyRenderIsFine() throws {
        XCTAssertEqual(try decode("[]"), [])
    }

    func testARenderThatIsNotAnArrayIsRefused() {
        XCTAssertEqual(refusal(#"{"type":"Text","text":"x"}"#), "a render must return an array of elements, not an object")
        XCTAssertEqual(refusal(#""text""#), "a render must return an array of elements, not a string")
        XCTAssertEqual(refusal("null"), "a render must return an array of elements, not nothing")
    }

    func testInvalidElementsSayWhatAndWhere() {
        XCTAssertEqual(refusal(#"["x"]"#), "[0]: an element is an object made with $.ui.*, not a string")
        XCTAssertTrue(refusal(#"[{"text":"x"}]"#).hasPrefix("[0]: an element needs a type"))
        XCTAssertTrue(refusal(#"[{"type":"Banner"}]"#).hasPrefix(#"[0]: unknown element type "Banner""#))
        XCTAssertEqual(refusal(#"[{"type":"Text"}]"#), "[0]: Text needs text, a string")
        XCTAssertEqual(refusal(#"[{"type":"Text","text":5}]"#), "[0]: Text needs text, a string")
        XCTAssertEqual(refusal(#"[{"type":"Text","text":"x","tone":"purple"}]"#),
                       "[0]: Text tone must be one of primary, secondary, tertiary, attention, error, success, working")
        XCTAssertEqual(refusal(#"[{"type":"Text","text":"x","bold":"yes"}]"#), "[0]: Text bold must be true or false")
        XCTAssertEqual(refusal(#"[{"type":"Column","children":[{"type":"Row","children":[{"type":"Text"}]}]}]"#),
                       "[0].children[0].children[0]: Text needs text, a string")
    }

    func testAFieldTheElementDoesNotHaveIsRefused() {
        XCTAssertEqual(refusal(#"[{"type":"Text","text":"x","font":"serif"}]"#),
                       #"[0]: Text has no field "font" (it has the fields text, tone, bold, color)"#)
        XCTAssertEqual(refusal(#"[{"type":"Divider","width":4}]"#), #"[0]: Divider has no field "width" (it has no fields)"#)
        XCTAssertEqual(refusal(#"[{"type":"List","items":[{"title":"a","size":3}]}]"#),
                       #"[0].items[0]: a list item has no field "size" (it has glyph, running, title, detail, tone, color, onClick)"#)
    }

    func testAListItemMayBeRunning() throws {
        XCTAssertEqual(try decode(#"[{"type":"List","items":[{"title":"a","running":true},{"title":"b","running":false},{"title":"c"}]}]"#),
                       [.list([ModListItem(title: "a", running: true), ModListItem(title: "b"), ModListItem(title: "c")])])
        XCTAssertEqual(refusal(#"[{"type":"List","items":[{"title":"a","running":"yes"}]}]"#), "[0].items[0]: List running must be true or false")
    }

    func testTheRunningMarkIsNotTheSessionsSpinner() {
        XCTAssertTrue(Set(TUIGlyph.runningFrames).isDisjoint(with: TUIGlyph.spinnerFrames))
        for frame in TUIGlyph.runningFrames {
            XCTAssertEqual(frame.unicodeScalars.count, 1)
            XCTAssertTrue(("\u{2801}"..."\u{28FF}").contains(frame.unicodeScalars.first!), "\(frame) is a braille cell with a dot in it: a blank one would blink")
        }
    }

    func testMetersNeedAValueFromZeroToOne() {
        XCTAssertEqual(refusal(#"[{"type":"Meter","label":"a","value":1.5}]"#), "[0]: Meter value is 1.5, but it must be from 0 to 1")
        XCTAssertEqual(refusal(#"[{"type":"Meter","label":"a","value":-0.1}]"#), "[0]: Meter value is -0.1, but it must be from 0 to 1")
        XCTAssertEqual(refusal(#"[{"type":"Meter","label":"a","value":"half"}]"#), "[0]: Meter needs value, a number from 0 to 1")
        XCTAssertEqual(refusal(#"[{"type":"Meter","value":0.5}]"#), "[0]: Meter needs label, a string")
        XCTAssertNoThrow(try decode(#"[{"type":"Meter","label":"a","value":0},{"type":"Meter","label":"b","value":1}]"#))
    }

    func testAGraphDecodesWithItsPoints() throws {
        XCTAssertEqual(try decode(#"[{"type":"Graph","label":"cores","detail":"8/12","points":[0,0.5,1],"tone":"attention"}]"#),
                       [.graph(label: "cores", detail: "8/12", points: [0, 0.5, 1], tone: .attention)])
        XCTAssertEqual(try decode(#"[{"type":"Row","tone":"error","children":[{"type":"Graph","label":"a","points":[]}]}]"#),
                       [.row([.graph(label: "a", detail: nil, points: [], tone: .error)])], "a row's tone reaches it, and it may have nothing to draw yet")
    }

    func testAGraphSaysWhatIsWrongWithItsPoints() {
        XCTAssertEqual(refusal(#"[{"type":"Graph","label":"a"}]"#), "[0]: Graph needs points, an array of numbers from 0 to 1")
        XCTAssertEqual(refusal(#"[{"type":"Graph","label":"a","points":[0.1,"x"]}]"#), "[0]: Graph needs points[1], a number from 0 to 1")
        XCTAssertEqual(refusal(#"[{"type":"Graph","label":"a","points":[0.1,1.5]}]"#), "[0]: Graph points[1] is 1.5, but it must be from 0 to 1")
        XCTAssertEqual(refusal(#"[{"type":"Graph","points":[0.1]}]"#), "[0]: Graph needs label, a string")
        let many = Array(repeating: "0", count: ModElement.graphPointLimit + 1).joined(separator: ",")
        XCTAssertEqual(refusal(#"[{"type":"Graph","label":"a","points":[\#(many)]}]"#), "[0]: Graph may have at most 240 points, not 241")
        XCTAssertEqual(refusal(#"[{"type":"Graph","label":"a","points":[]}]"#, inline: true),
                       "[0]: a bar widget is one line: only Text, Meter, Button, Badge and Row of those")
    }

    func testAGraphsLineRunsFromEdgeToEdge() {
        let size = CGSize(width: 100, height: 20)
        XCTAssertEqual(ModGraphLine.points([0, 0.5, 1], in: size), [CGPoint(x: 0, y: 20), CGPoint(x: 50, y: 10), CGPoint(x: 100, y: 0)])
        XCTAssertEqual(ModGraphLine.points([0.5], in: size), [CGPoint(x: 0, y: 10), CGPoint(x: 100, y: 10)], "one reading is a level line")
        XCTAssertEqual(ModGraphLine.points([], in: size), [])
    }

    func testActionsMustBeFunctions() {
        XCTAssertEqual(refusal(#"[{"type":"Button","title":"go"}]"#), "[0]: Button needs an onClick function")
        XCTAssertEqual(refusal(#"[{"type":"Button","title":"go","onClick":"run"}]"#), "[0]: Button onClick must be a function")
        XCTAssertEqual(refusal(#"[{"type":"Button","title":"go","onClick":{"$fn":3}}]"#, functions: 1), "[0]: Button onClick must be a function")
        XCTAssertEqual(refusal(#"[{"type":"List","items":[{"title":"a","onClick":5}]}]"#), "[0].items[0]: List onClick must be a function")
    }

    func testRowsAndColumnsNeedChildren() {
        XCTAssertEqual(refusal(#"[{"type":"Row"}]"#), "[0]: Row needs children, an array of elements")
        XCTAssertEqual(refusal(#"[{"type":"Column","children":"x"}]"#), "[0]: Column needs children, an array of elements")
        XCTAssertEqual(refusal(#"[{"type":"List"}]"#), "[0]: List needs items, an array")
    }

    func testImageHeightIsAWholeNumberOfRows() {
        XCTAssertEqual(refusal(#"[{"type":"Image","path":"a.png","maxHeight":0}]"#),
                       "[0]: Image maxHeight must be a whole number of rows from 1 to 100")
        XCTAssertEqual(refusal(#"[{"type":"Image","path":"a.png","maxHeight":2.5}]"#),
                       "[0]: Image maxHeight must be a whole number of rows from 1 to 100")
    }

    func testTextIsMadeSafeToShow() throws {
        let elements = try decode(#"[{"type":"Text","text":"a‮b\u0007c\nd"},{"type":"Meter","label":"x\ny","value":0.5}]"#)
        XCTAssertEqual(elements[0], .text("ab c\nd", tone: .primary, bold: false), "bidi overrides go, controls become spaces, lines stay")
        XCTAssertEqual(elements[1], .meter(label: "x y", value: 0.5, detail: nil), "a one-line field is one line")
        let long = String(repeating: "x", count: ModElement.textLimit + 50)
        guard case .text(let shown, _, _, _) = try decode(#"[{"type":"Text","text":"\#(long)"}]"#)[0] else { return XCTFail("not text") }
        XCTAssertEqual(shown.count, ModElement.textLimit)
        XCTAssertTrue(shown.hasSuffix("…"))
    }

    func testTheTreeHasLimits() {
        var deep = #"{"type":"Divider"}"#
        for _ in 0..<ModElement.depthLimit { deep = #"{"type":"Row","children":[\#(deep)]}"# }
        XCTAssertTrue(refusal("[\(deep)]").hasSuffix("elements are nested more than 12 deep"))

        let many = Array(repeating: #"{"type":"Divider"}"#, count: ModElement.nodeLimit + 1).joined(separator: ",")
        XCTAssertTrue(refusal("[\(many)]").hasSuffix("a render may have at most 1000 elements"))
    }

    func testABottomBarWidgetIsOneLine() throws {
        XCTAssertNoThrow(try decode(#"[{"type":"Row","children":[{"type":"Text","text":"a"},{"type":"Meter","label":"b","value":0.1}]}]"#, inline: true))
        XCTAssertEqual(refusal(#"[{"type":"Text","text":"a"},{"type":"Column","children":[]}]"#, inline: true),
                       "[1]: a bar widget is one line: only Text, Meter, Button, Badge and Row of those")
        XCTAssertEqual(refusal(#"[{"type":"Row","children":[{"type":"Divider"}]}]"#, inline: true),
                       "[0]: a bar widget is one line: only Text, Meter, Button, Badge and Row of those")
        XCTAssertNoThrow(try decode(#"[{"type":"Column","children":[]}]"#), "other surfaces take columns")
    }
}
