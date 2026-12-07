import XCTest
@testable import LinkCKit

/// The left column's attention list: what needs you, then errors, then usage limits, oldest first.
final class AttentionListTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_790_000_000)

    private func input(_ id: String, state: SessionState, tone: SessionRowStatus.Tone, limitRetry: String? = nil,
                       minutesAgo: Double = 0, project: String = "linkC") -> AttentionList.Input {
        AttentionList.Input(id: id, title: "t-\(id)", project: project, state: state, tone: tone,
                            limitRetry: limitRetry, since: base - minutesAgo * 60)
    }

    func testOnlyWhatWantsYouIsListed() {
        let items = AttentionList.build([
            input("work", state: .working, tone: .working),
            input("idle", state: .ready, tone: .quiet),
            input("ask", state: .waitingPermission, tone: .attention),
        ])
        XCTAssertEqual(items.map(\.id), ["ask"])
    }

    func testNeedsYouThenErrorsThenLimits() {
        let items = AttentionList.build([
            input("limit", state: .error, tone: .error, limitRetry: "retry 2h", minutesAgo: 30),
            input("err", state: .error, tone: .error, minutesAgo: 20),
            input("done", state: .finished, tone: .attention, minutesAgo: 1),
        ])
        XCTAssertEqual(items.map(\.id), ["done", "err", "limit"])
        XCTAssertEqual(items.map(\.status), [.needsYou, .error, .limited])
    }

    func testOldestFirstWithinAGroupThenById() {
        let items = AttentionList.build([
            input("b", state: .finished, tone: .attention, minutesAgo: 5),
            input("a", state: .finished, tone: .attention, minutesAgo: 5),
            input("old", state: .waitingPermission, tone: .attention, minutesAgo: 9),
        ])
        XCTAssertEqual(items.map(\.id), ["old", "a", "b"])
    }

    func testARowCarriesTitleProjectAndALimitsRetry() throws {
        let item = try XCTUnwrap(AttentionList.build([
            input("limit", state: .error, tone: .error, limitRetry: "retry 2h", project: "rars-mcp"),
        ]).first)
        XCTAssertEqual(item.title, "t-limit")
        XCTAssertEqual(item.project, "rars-mcp")
        XCTAssertEqual(item.trailing, "retry 2h")
    }

    func testEmptyWhenNothingWantsYou() {
        XCTAssertTrue(AttentionList.build([]).isEmpty)
        XCTAssertTrue(AttentionList.build([input("w", state: .working, tone: .working)]).isEmpty)
    }

    // MARK: - Once seen, an item leaves

    /// Every kind of item follows one rule: seen since its state began, it leaves the list.
    func testAnItemSeenSinceItsStateBeganLeavesTheList() {
        let items = AttentionList.build([
            input("ask", state: .waitingPermission, tone: .attention, minutesAgo: 9),
            input("done", state: .finished, tone: .attention, minutesAgo: 8),
            input("err", state: .error, tone: .error, minutesAgo: 7),
            input("limit", state: .error, tone: .error, limitRetry: "retry 14m", minutesAgo: 6),
            input("other", state: .waitingPermission, tone: .attention, minutesAgo: 5),
        ], lastSeen: [
            "ask": base, "done": base, "err": base, "limit": base,
        ])
        XCTAssertEqual(items.map(\.id), ["other"], "only what nobody has looked at since it began stays")
    }

    func testSeenAtTheMomentTheStateBeganCounts() {
        let items = AttentionList.build([
            input("limit", state: .error, tone: .error, limitRetry: "retry 14m", minutesAgo: 3),
        ], lastSeen: ["limit": base - 3 * 60])
        XCTAssertTrue(items.isEmpty)
    }

    /// A new limit or a new permission prompt is a new state: it began after the last look.
    func testAStateThatBeganAfterTheLastLookIsListedAgain() {
        let seenAt = base - 10 * 60
        let items = AttentionList.build([
            input("limit", state: .error, tone: .error, limitRetry: "retry 14m", minutesAgo: 2),
            input("ask", state: .waitingPermission, tone: .attention, minutesAgo: 1),
        ], lastSeen: ["limit": seenAt, "ask": seenAt])
        XCTAssertEqual(items.map(\.id), ["ask", "limit"])
    }

    func testNoLooksListsEverything() {
        let items = AttentionList.build([input("limit", state: .error, tone: .error, limitRetry: "retry 14m")])
        XCTAssertEqual(items.map(\.id), ["limit"])
    }
}
