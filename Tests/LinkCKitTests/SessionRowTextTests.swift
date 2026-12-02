import XCTest
@testable import LinkCKit

/// A session row's dim second line: the model as a person reads it, then what the session is doing.
final class SessionRowTextTests: XCTestCase {
    func testModelThenActivity() {
        XCTAssertEqual(SessionRowText.detail(model: "claude-opus-5-5", activity: "Reviewing PR #107"),
                       "Opus 5.5 · Reviewing PR #107")
    }

    func testEitherHalfAlone() {
        XCTAssertEqual(SessionRowText.detail(model: "gpt-5", activity: nil), "gpt-5")
        XCTAssertEqual(SessionRowText.detail(model: nil, activity: "$ swift test"), "$ swift test")
    }

    func testBlankHalvesCountAsMissing() {
        XCTAssertEqual(SessionRowText.detail(model: "  ", activity: "Thinking…"), "Thinking…")
        XCTAssertEqual(SessionRowText.detail(model: "gpt-5", activity: " \n"), "gpt-5")
    }

    func testNoLineWhenBothAreMissing() {
        XCTAssertNil(SessionRowText.detail(model: nil, activity: nil))
        XCTAssertNil(SessionRowText.detail(model: "", activity: ""))
    }
}
