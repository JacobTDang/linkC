import XCTest
@testable import LinkCKit

final class TornOffTests: XCTestCase {
    private let frame = TornOffFrame(x: 10, y: 20, w: 720, h: 460)

    func testAddingKeepsOrderAndNeverDuplicates() {
        let other = TornOffFrame(x: 0, y: 0, w: 1, h: 1)
        let torn = TornOff().adding(.terminal("A"), frame: frame).adding(.split("/p"), frame: frame)
            .adding(.terminal("A"), frame: other)
        XCTAssertEqual(torn.windows.map(\.item), [.terminal("A"), .split("/p")])
        XCTAssertEqual(torn.frame(of: .terminal("A")), frame, "an item already open keeps its frame")
    }

    func testRemovingAndFraming() {
        let moved = TornOffFrame(x: 5, y: 5, w: 800, h: 500)
        let torn = TornOff().adding(.terminal("A"), frame: frame).adding(.terminal("B"), frame: frame)
        XCTAssertEqual(torn.removing(.terminal("A")).windows.map(\.item), [.terminal("B")])
        XCTAssertEqual(torn.framing(.terminal("B"), to: moved).frame(of: .terminal("B")), moved)
        XCTAssertEqual(torn.framing(.terminal("Z"), to: moved), torn, "framing an item that isn't open changes nothing")
        XCTAssertTrue(TornOff().isEmpty)
    }

    /// A terminal window wins over a split window holding the same terminal; an inactive split holds
    /// nothing; anything else lives in the panel (nil).
    func testTheHostRule() {
        let splits = ["/p": ProjectSplit(members: ["A", "B", "C"]), "/q": ProjectSplit(members: ["X", "Y"])]
        let live: [String: Set<String>] = ["/p": ["A", "B", "C"], "/q": ["X"]]
        let torn = TornOff().adding(.split("/p"), frame: frame).adding(.terminal("B"), frame: frame)
            .adding(.split("/q"), frame: frame)
        let host = { (id: String) in torn.host(of: id, splits: splits) { live[$0] ?? [] } }
        XCTAssertEqual(host("A"), .split("/p"))
        XCTAssertEqual(host("B"), .terminal("B"), "its own window wins over the grid's")
        XCTAssertNil(host("X"), "a split with one live pane is not active: X stays in the panel")
        XCTAssertNil(host("Z"))
    }

    /// A live terminal of the project that isn't one of the split's panes stays in the panel.
    func testALiveNonMemberHasNoGridHost() {
        let splits = ["/p": ProjectSplit(members: ["A", "B", "C"])]
        let torn = TornOff().adding(.split("/p"), frame: frame)
        XCTAssertNil(torn.host(of: "D", splits: splits) { _ in ["A", "B", "C", "D"] })
    }

    func testAMemberThatIsNotLiveHasNoGridHost() {
        let splits = ["/p": ProjectSplit(members: ["A", "B", "C"])]
        let torn = TornOff().adding(.split("/p"), frame: frame)
        XCTAssertNil(torn.host(of: "C", splits: splits) { _ in ["A", "B"] })
    }

    /// Asked for every sidebar row, so the splits (a filesystem call per key) are built only when a
    /// split window could hold the terminal.
    func testTheSplitsAreReadOnlyWhenASplitWindowIsOpen() {
        var reads = 0
        func splits() -> [String: ProjectSplit] {
            reads += 1
            return ["/p": ProjectSplit(members: ["A", "B"])]
        }
        let terminals = TornOff().adding(.terminal("A"), frame: frame)
        XCTAssertEqual(terminals.host(of: "A", splits: splits()) { _ in ["A", "B"] }, .terminal("A"))
        XCTAssertNil(terminals.host(of: "B", splits: splits()) { _ in ["A", "B"] })
        XCTAssertEqual(reads, 0, "only terminal windows are open: the splits are never built")

        let withSplit = terminals.adding(.split("/p"), frame: frame)
        XCTAssertEqual(withSplit.host(of: "B", splits: splits()) { _ in ["A", "B"] }, .split("/p"))
        XCTAssertEqual(reads, 1)
        XCTAssertEqual(withSplit.host(of: "A", splits: splits()) { _ in ["A", "B"] }, .terminal("A"),
                       "its own window answers before the splits are read")
        XCTAssertEqual(reads, 1)
    }

    func testPruningClosesWhatIsGone() {
        let torn = TornOff().adding(.terminal("A"), frame: frame).adding(.terminal("GONE"), frame: frame)
            .adding(.split("/p"), frame: frame).adding(.split("/dead"), frame: frame)
        let result = torn.pruned(liveTerminals: ["A"], activeSplits: ["/p"], openBrowsers: [])
        XCTAssertEqual(result.kept.windows.map(\.item), [.terminal("A"), .split("/p")])
        XCTAssertEqual(result.closed, [.terminal("GONE"), .split("/dead")])
    }

    /// A browser's window stays while its Browser is added, whatever the terminals do.
    func testPruningClosesTheWindowOfABrowserThatWasClosed() {
        let torn = TornOff().adding(.browser("/p"), frame: frame).adding(.browser("/q"), frame: frame)
        let result = torn.pruned(liveTerminals: [], activeSplits: [], openBrowsers: ["/p"])
        XCTAssertEqual(result.kept.windows.map(\.item), [.browser("/p")])
        XCTAssertEqual(result.closed, [.browser("/q")])
    }

    /// The Browser's one live view is in its window while that is open; a split window holding it live
    /// holds it otherwise, as with a terminal.
    func testABrowserWindowHostsItsProjectsBrowser() {
        let browser = ProjectTabs.browserID(canonical: "/p")
        let splits = ["/p": ProjectSplit(members: ["A", browser])]
        let torn = TornOff().adding(.split("/p"), frame: frame)
        XCTAssertEqual(torn.host(of: browser, splits: splits) { _ in ["A", browser] }, .split("/p"))
        XCTAssertEqual(torn.adding(.browser("/p"), frame: frame).host(of: browser, splits: splits) { _ in ["A", browser] },
                       .browser("/p"))
        XCTAssertNil(TornOff().adding(.browser("/q"), frame: frame).host(of: browser, splits: [:]) { _ in [] })
    }

    func testItemsRoundTripThroughJSON() throws {
        let torn = TornOff().adding(.terminal("A"), frame: frame).adding(.split("/p q"), frame: frame)
            .adding(.browser("/p q"), frame: frame)
        let data = try JSONEncoder().encode(torn.windows)
        XCTAssertEqual(try JSONDecoder().decode([TornOffWindow].self, from: data), torn.windows)
    }

    // MARK: Placing a new window

    private let screen = CGRect(x: 0, y: 0, width: 1600, height: 900)

    func testADefaultSizeForEachKindOfItem() {
        XCTAssertEqual(TornOffItem.terminal("A").defaultSize, CGSize(width: 720, height: 460))
        XCTAssertEqual(TornOffItem.split("/p").defaultSize, CGSize(width: 960, height: 600))
        XCTAssertEqual(TornOffItem.browser("/p").defaultSize, CGSize(width: 1024, height: 720))
    }

    func testAWindowIsCentredOnThePoint() {
        let placed = TornOffFrame.placed(size: CGSize(width: 720, height: 460), centredOn: CGPoint(x: 800, y: 450), within: screen)
        XCTAssertEqual(placed, TornOffFrame(x: 440, y: 220, w: 720, h: 460))
    }

    func testAWindowDroppedNearAnEdgeIsPulledBackOntoTheScreen() {
        let size = CGSize(width: 720, height: 460)
        XCTAssertEqual(TornOffFrame.placed(size: size, centredOn: CGPoint(x: 1590, y: 450), within: screen),
                       TornOffFrame(x: 880, y: 220, w: 720, h: 460), "right edge")
        XCTAssertEqual(TornOffFrame.placed(size: size, centredOn: CGPoint(x: 5, y: 5), within: screen),
                       TornOffFrame(x: 0, y: 0, w: 720, h: 460), "bottom left corner")
        XCTAssertEqual(TornOffFrame.placed(size: size, centredOn: CGPoint(x: 800, y: 899), within: screen),
                       TornOffFrame(x: 440, y: 440, w: 720, h: 460), "top edge")
    }

    /// The visible frame of a second screen can start at any offset, negative ones included.
    func testPlacingWithinAScreenThatDoesNotStartAtTheOrigin() {
        let left = CGRect(x: -1440, y: 100, width: 1440, height: 800)
        let placed = TornOffFrame.placed(size: CGSize(width: 960, height: 600), centredOn: CGPoint(x: -20, y: 150), within: left)
        XCTAssertEqual(placed, TornOffFrame(x: -960, y: 100, w: 960, h: 600))
    }

    func testAWindowLargerThanTheScreenShrinksToIt() {
        let small = CGRect(x: 0, y: 0, width: 800, height: 500)
        let placed = TornOffFrame.placed(size: CGSize(width: 960, height: 600), centredOn: CGPoint(x: 400, y: 250), within: small)
        XCTAssertEqual(placed, TornOffFrame(x: 0, y: 0, w: 800, h: 500))
    }

    func testAWindowOpensBesideThePanelWithAGap() {
        let panel = CGRect(x: 100, y: 300, width: 500, height: 520)
        let placed = TornOffFrame.placed(size: CGSize(width: 720, height: 460), beside: panel, within: screen)
        XCTAssertEqual(placed, TornOffFrame(x: 624, y: 360, w: 720, h: 460), "24 pt right of the panel, top edges level")
    }

    func testAWindowGoesLeftOfAPanelThatLeavesNoRoomOnTheRight() {
        let panel = CGRect(x: 1100, y: 300, width: 480, height: 580)
        let placed = TornOffFrame.placed(size: CGSize(width: 720, height: 460), beside: panel, within: screen)
        XCTAssertEqual(placed, TornOffFrame(x: 356, y: 420, w: 720, h: 460))
    }

    func testAWindowWithRoomOnNeitherSideOfThePanelIsClampedOnScreen() {
        let panel = CGRect(x: 300, y: 100, width: 1000, height: 700)
        let placed = TornOffFrame.placed(size: CGSize(width: 720, height: 460), beside: panel, within: screen)
        XCTAssertEqual(placed, TornOffFrame(x: 880, y: 340, w: 720, h: 460))
    }

    // MARK: Following the model: which windows to open and close

    func testNothingChangesWhileTheWindowsMatch() {
        let torn = TornOff().adding(.terminal("A"), frame: frame).adding(.split("/p"), frame: frame)
        let changes = torn.changes(from: [.terminal("A"), .split("/p")])
        XCTAssertTrue(changes.toOpen.isEmpty)
        XCTAssertTrue(changes.toClose.isEmpty)
    }

    func testNewEntriesOpenAtTheirFramesInTheOrderTheyWereAdded() {
        let moved = TornOffFrame(x: 5, y: 5, w: 800, h: 500)
        let torn = TornOff().adding(.terminal("A"), frame: frame).adding(.terminal("B"), frame: moved)
            .adding(.split("/p"), frame: frame)
        let changes = torn.changes(from: [.terminal("A")])
        XCTAssertEqual(changes.toOpen, [TornOffWindow(item: .terminal("B"), frame: moved),
                                        TornOffWindow(item: .split("/p"), frame: frame)])
        XCTAssertTrue(changes.toClose.isEmpty)
    }

    func testWindowsWhoseEntryIsGoneClose() {
        let torn = TornOff().adding(.terminal("A"), frame: frame)
        let changes = torn.changes(from: [.terminal("A"), .terminal("GONE"), .split("/dead")])
        XCTAssertTrue(changes.toOpen.isEmpty)
        XCTAssertEqual(changes.toClose, [.terminal("GONE"), .split("/dead")])
    }

    func testEveryWindowOpensWhenNoneIsOpen() {
        let torn = TornOff().adding(.terminal("A"), frame: frame).adding(.terminal("B"), frame: frame)
        XCTAssertEqual(torn.changes(from: []).toOpen.map(\.item), [.terminal("A"), .terminal("B")])
        XCTAssertEqual(TornOff().changes(from: [.terminal("A")]).toClose, [.terminal("A")])
    }

    // MARK: Frames and screens

    func testAFrameConvertsToAndFromARect() {
        let rect = CGRect(x: -20, y: 40, width: 720, height: 460)
        XCTAssertEqual(TornOffFrame(rect), TornOffFrame(x: -20, y: 40, w: 720, h: 460))
        XCTAssertEqual(TornOffFrame(rect).rect, rect)
    }

    func testAFrameOnAScreenStaysWhereItWas() {
        let saved = TornOffFrame(x: 100, y: 50, w: 720, h: 460)
        XCTAssertEqual(saved.clamped(within: [screen]), saved)
    }

    /// The display the window was on was unplugged: it comes back on the screen that is left.
    func testAFrameOnAScreenThatIsGoneMovesOntoTheOneThatIsLeft() {
        let saved = TornOffFrame(x: 2000, y: 100, w: 720, h: 460)
        XCTAssertEqual(saved.clamped(within: [screen]), TornOffFrame(x: 880, y: 100, w: 720, h: 460))
        let above = TornOffFrame(x: 100, y: 3000, w: 720, h: 460)
        XCTAssertEqual(above.clamped(within: [screen]), TornOffFrame(x: 100, y: 440, w: 720, h: 460))
    }

    func testAFrameHangingOffAnEdgeIsPulledBackOnScreen() {
        let saved = TornOffFrame(x: 1300, y: -100, w: 720, h: 460)
        XCTAssertEqual(saved.clamped(within: [screen]), TornOffFrame(x: 880, y: 0, w: 720, h: 460))
    }

    /// With two screens it goes to the one holding most of the window, whichever comes first.
    func testAFrameGoesToTheScreenHoldingMostOfIt() {
        let right = CGRect(x: 1600, y: 0, width: 1200, height: 800)
        let saved = TornOffFrame(x: 1500, y: 100, w: 720, h: 460)   // 100 pt on the first screen, 620 on the second
        XCTAssertEqual(saved.clamped(within: [screen, right]), TornOffFrame(x: 1600, y: 100, w: 720, h: 460))
    }

    func testAFrameAlreadyOnTheSecondScreenIsLeftAlone() {
        let right = CGRect(x: 1600, y: 0, width: 1200, height: 800)
        let saved = TornOffFrame(x: 1700, y: 100, w: 720, h: 460)
        XCTAssertEqual(saved.clamped(within: [screen, right]), saved)
    }

    func testAFrameWithNoOverlapGoesToTheFirstScreen() {
        let right = CGRect(x: 1600, y: 0, width: 1200, height: 800)
        let saved = TornOffFrame(x: 5000, y: 5000, w: 720, h: 460)
        XCTAssertEqual(saved.clamped(within: [screen, right]), TornOffFrame(x: 880, y: 440, w: 720, h: 460))
    }

    func testAFrameLargerThanTheScreenShrinksToIt() {
        let small = CGRect(x: 0, y: 0, width: 800, height: 500)
        XCTAssertEqual(TornOffFrame(x: 50, y: 50, w: 960, h: 600).clamped(within: [small]),
                       TornOffFrame(x: 0, y: 0, w: 800, h: 500))
    }

    func testWithNoScreensAFrameIsKept() {
        let saved = TornOffFrame(x: 2000, y: 100, w: 720, h: 460)
        XCTAssertEqual(saved.clamped(within: []), saved)
    }

    // MARK: Titles

    func testASplitWindowIsTitledWithItsProjectsFolder() {
        XCTAssertEqual(TornOffItem.splitTitle(project: "/Users/me/Projects/linkC"), "linkC \u{2014} Group")
        XCTAssertEqual(TornOffItem.splitTitle(project: "/Users/me/Projects/linkC/"), "linkC \u{2014} Group")
    }

    func testABrowserWindowIsTitledWithItsProjectsFolder() {
        XCTAssertEqual(TornOffItem.browserTitle(project: "/Users/me/Projects/linkC"), "linkC \u{2014} Browser")
    }

    /// The batch answer is the single answer for every id, from one read of the splits.
    func testHostsAgreesWithHostForEveryIdAndReadsTheSplitsOnce() {
        let splits = ["/p": ProjectSplit(members: ["A", "B", "C"]), "/q": ProjectSplit(members: ["X", "Y"])]
        let live: [String: Set<String>] = ["/p": ["A", "B", "C", "D"], "/q": ["X"]]
        let torn = TornOff().adding(.split("/p"), frame: frame).adding(.terminal("B"), frame: frame)
            .adding(.split("/q"), frame: frame)
        var reads = 0
        let ids = ["A", "B", "C", "D", "X", "Y", "Z"]
        let batch = torn.hosts(of: ids, splits: { reads += 1; return splits }()) { live[$0] ?? [] }
        XCTAssertEqual(reads, 1)
        for id in ids {
            XCTAssertEqual(batch[id], torn.host(of: id, splits: splits) { live[$0] ?? [] }, id)
        }
        XCTAssertEqual(batch.count, 3, "only ids that live in a window: A, B, C")
    }

    func testHostsReadsNoSplitsWithoutASplitWindow() {
        var reads = 0
        let torn = TornOff().adding(.terminal("A"), frame: frame)
        let batch = torn.hosts(of: ["A", "B"], splits: { reads += 1; return [:] }()) { _ in [] }
        XCTAssertEqual(batch, ["A": TornOffItem.terminal("A")])
        XCTAssertEqual(reads, 0)
    }
}
