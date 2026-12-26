import XCTest
@testable import LinkCKit

final class ProjectSplitTests: XCTestCase {
    func testDroppingOnASingleTerminalMakesASplitOfBothFocusedOnTheDroppedOne() throws {
        let split = try ProjectSplit(members: ["A"]).adding("B", onto: "A", edge: .right)
        XCTAssertEqual(split.members, ["A", "B"])
        XCTAssertEqual(split.focused, "B")
    }

    func testTheEdgeDecidesThePosition() throws {
        let split = try ProjectSplit(members: ["A", "B"]).adding("C", onto: "B", edge: .left)
        XCTAssertEqual(split.members, ["A", "C", "B"])
    }

    func testDroppingAMemberMovesIt() throws {
        let split = try ProjectSplit(members: ["A", "B", "C"]).adding("A", onto: "C", edge: .right)
        XCTAssertEqual(split.members, ["B", "C", "A"])
    }

    func testDroppingATerminalOnItselfChangesNothing() throws {
        let split = ProjectSplit(members: ["A", "B"], focused: "A")
        XCTAssertEqual(try split.adding("B", onto: "B", edge: .left), split)
    }

    func testANinthTerminalIsRefusedButAMoveAtEightIsNot() throws {
        let full = ProjectSplit(members: (1...8).map { "T\($0)" })
        XCTAssertThrowsError(try full.adding("T9", onto: "T1", edge: .left)) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .full)
        }
        XCTAssertEqual(try full.adding("T8", onto: "T1", edge: .left).members.first, "T8")
    }

    func testATargetOutsideTheSplitIsRefused() {
        XCTAssertThrowsError(try ProjectSplit(members: ["A", "B"]).adding("C", onto: "Z", edge: .left)) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .targetNotInSplit)
        }
    }

    // MARK: - Opening beside

    func testOpeningBesideStartsASplitWithWhatIsOnScreen() throws {
        let split = try ProjectSplit.opening("B", beside: "A", into: nil, splittable: project)
        XCTAssertEqual(split.layout, .node(axis: .horizontal, children: [.leaf("A"), .leaf("B")], shares: [0.5, 0.5]))
        XCTAssertEqual(split.focused, "B")
    }

    func testOpeningBesideJoinsTheRightEndOfTheSplit() throws {
        let existing = ProjectSplit(members: ["A", "B"], focused: "A")
        let split = try ProjectSplit.opening("C", beside: nil, into: existing, splittable: project)
        XCTAssertEqual(split.members, ["A", "B", "C"])
        XCTAssertEqual(split.focused, "C")
    }

    /// The tab on screen is not in the project's split: it joins too, so nothing the user looks at goes away.
    func testOpeningBesideATabOutsideTheSplitTakesThatTabAlong() throws {
        let existing = ProjectSplit(members: ["A", "B"], focused: "A")
        let split = try ProjectSplit.opening("D", beside: "C", into: existing, splittable: project)
        XCTAssertEqual(split.members, ["A", "B", "C", "D"])
        XCTAssertEqual(split.focused, "D")
    }

    /// A split with one live member left is not showing: it does not come back for this.
    func testOpeningBesideForgetsASplitThatIsNotShowing() throws {
        let gone = ProjectSplit(members: ["D", "Z"], focused: "D")
        XCTAssertEqual(try ProjectSplit.opening("B", beside: "A", into: gone, splittable: project).members, ["A", "B"])
    }

    func testOpeningBesideIsRefusedWhenThereIsNoRoomOrNothingToOpenBeside() throws {
        let members = (1...8).map { "T\($0)" }
        let seven = try ProjectSplit.opening("T9", beside: "T8", into: ProjectSplit(members: Array(members.prefix(7))), splittable: Set(members + ["T9"]))
        XCTAssertEqual(seven.members, Array(members.prefix(7)) + ["T9"], "room for one: the tab on screen stays out")
        XCTAssertThrowsError(try ProjectSplit.opening("T9", beside: nil, into: ProjectSplit(members: members),
                                                      splittable: Set(members + ["T9"]))) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .full)
        }
        for onScreen in [nil, "A", "X"] {
            XCTAssertThrowsError(try ProjectSplit.opening("A", beside: onScreen, into: nil, splittable: project)) {
                XCTAssertEqual($0 as? ProjectSplit.Refusal, .nothingBeside)
            }
        }
        XCTAssertThrowsError(try ProjectSplit.opening("X", beside: "A", into: nil, splittable: project)) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .notSplittable)
        }
    }

    /// The menu offers it only where it would do something; a full split still offers it, and says why not.
    func testWhereOpeningBesideIsOffered() {
        let existing = ProjectSplit(members: ["A", "B"], focused: "A")
        XCTAssertTrue(ProjectSplit.offersBeside("B", onScreen: "A", in: nil, splittable: project))
        XCTAssertTrue(ProjectSplit.offersBeside("C", onScreen: nil, in: existing, splittable: project))
        XCTAssertFalse(ProjectSplit.offersBeside("A", onScreen: "C", in: existing, splittable: project), "it is in the split")
        XCTAssertFalse(ProjectSplit.offersBeside("C", onScreen: "C", in: existing, splittable: project), "it is on screen")
        XCTAssertFalse(ProjectSplit.offersBeside("A", onScreen: "A", in: nil, splittable: project))
        XCTAssertFalse(ProjectSplit.offersBeside("A", onScreen: nil, in: nil, splittable: project))
        XCTAssertFalse(ProjectSplit.offersBeside("X", onScreen: "A", in: nil, splittable: project))
    }

    // MARK: - The drop rule

    private let project: Set<String> = ["A", "B", "C", "D"]

    func testDroppingOnATerminalWithNoSplitStartsOneFromTheTarget() throws {
        let split = try ProjectSplit.dropping("B", onto: "A", edge: .left, into: nil, splittable: project)
        XCTAssertEqual(split.members, ["B", "A"])
        XCTAssertEqual(split.focused, "B")
    }

    func testDroppingOnAMemberJoinsTheExistingSplit() throws {
        let existing = ProjectSplit(members: ["A", "B"], focused: "A")
        let split = try ProjectSplit.dropping("C", onto: "B", edge: .right, into: existing, splittable: project)
        XCTAssertEqual(split.members, ["A", "B", "C"])
        XCTAssertEqual(split.focused, "C")
    }

    func testDroppingOnATerminalOutsideAShowingSplitIsRefused() {
        let existing = ProjectSplit(members: ["A", "B"], focused: "A")
        XCTAssertThrowsError(try ProjectSplit.dropping("D", onto: "C", edge: .right, into: existing, splittable: project)) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .splitAlreadyShowing)
        }
    }

    /// A split with fewer than two live members isn't showing, so a drop elsewhere may replace it.
    func testDroppingOnATerminalOutsideASplitThatIsNotShowingReplacesIt() throws {
        for existing in [ProjectSplit(members: ["A", "GONE"], focused: "A"), ProjectSplit(members: ["A"], focused: "A"), ProjectSplit()] {
            let split = try ProjectSplit.dropping("D", onto: "C", edge: .right, into: existing, splittable: project)
            XCTAssertEqual(split.members, ["C", "D"])
            XCTAssertEqual(split.focused, "D")
        }
    }

    /// The split the user sees is its live members: members that are gone count for nothing.
    func testMembersThatAreNotLiveDoNotCountTowardsTheCap() throws {
        let live = (1...6).map { "T\($0)" }
        let existing = ProjectSplit(members: ["GONE1", "GONE2"] + live, focused: "T1")
        let splittable = Set(live + ["T7", "T8"])
        var split = try ProjectSplit.dropping("T7", onto: "T1", edge: .left, into: existing, splittable: splittable)
        split = try ProjectSplit.dropping("T8", onto: "T1", edge: .left, into: split, splittable: splittable)
        XCTAssertEqual(split.members.count, 8)
        XCTAssertFalse(split.members.contains { $0.hasPrefix("GONE") })
    }

    func testMembersThatAreNotLiveDoNotShiftWhereADropLands() throws {
        let existing = ProjectSplit(members: ["GONE", "A", "B"], focused: "A")
        let split = try ProjectSplit.dropping("C", onto: "A", edge: .left, into: existing, splittable: project)
        XCTAssertEqual(split.members, ["C", "A", "B"])
    }

    func testMovingAMemberIgnoresMembersThatAreNotLive() throws {
        let existing = ProjectSplit(members: ["GONE", "A", "B", "C"], focused: "A")
        let split = try ProjectSplit.dropping("A", onto: "C", edge: .right, into: existing, splittable: project)
        XCTAssertEqual(split.members, ["B", "C", "A"])
    }

    func testDroppingAMemberOnAnotherMovesIt() throws {
        let existing = ProjectSplit(members: ["A", "B", "C"], focused: "A")
        let split = try ProjectSplit.dropping("A", onto: "C", edge: .right, into: existing, splittable: project)
        XCTAssertEqual(split.members, ["B", "C", "A"])
    }

    func testDroppingATerminalOnItselfIsRefusedWithOrWithoutASplit() {
        let existing = ProjectSplit(members: ["A", "B"], focused: "A")
        for split in [existing, nil] {
            XCTAssertThrowsError(try ProjectSplit.dropping("A", onto: "A", edge: .left, into: split, splittable: project)) {
                XCTAssertEqual($0 as? ProjectSplit.Refusal, .onItself)
            }
        }
    }

    func testATerminalOfAnotherProjectIsRefused() {
        XCTAssertThrowsError(try ProjectSplit.dropping("X", onto: "A", edge: .left, into: nil, splittable: project)) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .notSplittable)
        }
    }

    func testATargetOfAnotherProjectIsRefused() {
        let existing = ProjectSplit(members: ["A", "B"])
        XCTAssertThrowsError(try ProjectSplit.dropping("A", onto: "X", edge: .left, into: existing, splittable: project)) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .notSplittable)
        }
    }

    func testANinthTerminalIsRefusedWhateverTheProject() {
        let members = (1...8).map { "T\($0)" }
        let full = ProjectSplit(members: members)
        let splittable = Set(members + ["T9"])
        XCTAssertThrowsError(try ProjectSplit.dropping("T9", onto: "T1", edge: .left, into: full, splittable: splittable)) {
            XCTAssertEqual($0 as? ProjectSplit.Refusal, .full)
        }
        XCTAssertEqual(try ProjectSplit.dropping("T8", onto: "T1", edge: .left, into: full, splittable: splittable).members.first, "T8")
    }

    func testRemovingTheFocusedMemberFocusesItsNeighbour() {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: "B").removing("B")
        XCTAssertEqual(split.members, ["A", "C"])
        XCTAssertEqual(split.focused, "C")
        XCTAssertEqual(ProjectSplit(members: ["A", "B"], focused: "B").removing("B").focused, "A")
    }

    func testPruningKeepsOnlyKnownIDsAndRepairsFocus() {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: "B").pruned(keeping: ["A", "C"])
        XCTAssertEqual(split.members, ["A", "C"])
        XCTAssertEqual(split.focused, "C", "the one that takes its place, as when it is taken out")
        XCTAssertEqual(ProjectSplit(members: ["A", "B", "C"], focused: "C").pruned(keeping: ["A", "B"]).focused, "B")
    }

    /// A row stays where the user works when the focused pane ends: the focus goes next door, not to the first pane.
    func testAFocusedPaneThatIsNotLiveGivesWayToItsNeighbour() {
        let split = ProjectSplit(members: ["A", "B", "C", "D", "E"], focused: "D")
        XCTAssertEqual(split.focusedLive(in: ["A", "B", "C", "E"]), "E")
        XCTAssertEqual(split.focusedLive(in: ["A", "B", "C"]), "C")
        XCTAssertEqual(split.selectionTarget(in: ["A", "B", "C", "E"], selectable: { $0 != "E" }), "C")
        XCTAssertEqual(ProjectSplit(members: ["A", "B"]).focusedLive(in: ["A", "B"]), "A", "no focus: the first")
    }

    func testOnlyLiveMembersCountTowardsAnActiveSplit() {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: "C")
        XCTAssertEqual(split.liveMembers(in: ["A", "C"]), ["A", "C"])
        XCTAssertTrue(split.isActive(liveIDs: ["A", "C"]))
        XCTAssertFalse(split.isActive(liveIDs: ["A"]))
        XCTAssertEqual(split.focusedLive(in: ["A"]), "A", "a focused member that isn't live gives way to a live one")
        XCTAssertEqual(split.focusedLive(in: ["A", "C"]), "C")
    }

    func testFocusingOnlyAcceptsMembers() {
        let split = ProjectSplit(members: ["A", "B"], focused: "A")
        XCTAssertEqual(split.focusing("B").focused, "B")
        XCTAssertEqual(split.focusing("Z").focused, "A")
    }

    func testMidListForwardMove() throws {
        let split = try ProjectSplit(members: ["A", "B", "C", "D"]).adding("A", onto: "C", edge: .right)
        XCTAssertEqual(split.members, ["B", "C", "A", "D"])
        XCTAssertEqual(split.focused, "A")
    }

    func testFocusAfterMove() throws {
        let split = try ProjectSplit(members: ["A", "B", "C"], focused: "B").adding("A", onto: "C", edge: .right)
        XCTAssertEqual(split.focused, "A", "the moved terminal takes the focus from the one that had it")
    }

    func testRemovingUnfocusedMemberKeepsFocus() {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: "A").removing("B")
        XCTAssertEqual(split.members, ["A", "C"])
        XCTAssertEqual(split.focused, "A")
    }

    func testRemovingFirstMemberKeepsFocusIfNotRemoved() {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: "B").removing("A")
        XCTAssertEqual(split.members, ["B", "C"])
        XCTAssertEqual(split.focused, "B")
    }

    func testRemovingOnlyMemberClearsFocus() {
        let split = ProjectSplit(members: ["A"], focused: "A").removing("A")
        XCTAssertEqual(split.members, [])
        XCTAssertEqual(split.focused, nil)
    }

    func testRemovingNonMemberNoChange() {
        let split = ProjectSplit(members: ["A", "B"], focused: "A")
        XCTAssertEqual(split.removing("Z"), split)
    }

    func testPruningKeepsSurvivingFocus() {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: "B").pruned(keeping: ["A", "B", "C"])
        XCTAssertEqual(split.focused, "B")
    }

    func testPruningNilFocusBecomesFirstKept() {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: nil).pruned(keeping: ["A", "B"])
        XCTAssertEqual(split.focused, "A")
    }

    func testSevenToEightJoinSucceeds() throws {
        let partial = ProjectSplit(members: (1...7).map { "T\($0)" })
        let full = try partial.adding("T8", onto: "T1", edge: .left)
        XCTAssertEqual(full.members.count, 8)
    }

    func testAtEightMoveKeepsCountAtEight() throws {
        let full = ProjectSplit(members: (1...8).map { "T\($0)" })
        let moved = try full.adding("T1", onto: "T8", edge: .right)
        XCTAssertEqual(moved.members.count, 8)
    }

    func testCodableRoundTrip() throws {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: "B")
        let encoded = try JSONEncoder().encode(split)
        let decoded = try JSONDecoder().decode(ProjectSplit.self, from: encoded)
        XCTAssertEqual(decoded, split)
    }

    func testCodableRoundTripWithNilFocus() throws {
        let split = ProjectSplit(members: ["A", "B", "C"], focused: nil)
        let encoded = try JSONEncoder().encode(split)
        let decoded = try JSONDecoder().decode(ProjectSplit.self, from: encoded)
        XCTAssertEqual(decoded, split)
    }

    // MARK: - Decoding a stored split

    private func decode(_ json: String) throws -> ProjectSplit {
        try JSONDecoder().decode(ProjectSplit.self, from: Data(json.utf8))
    }

    func testADecodedSplitKeepsOnlyTheFirstOfADuplicateMember() throws {
        let split = try decode(#"{"members":["A","B","A","C","B"],"focused":"C"}"#)
        XCTAssertEqual(split.members, ["A", "B", "C"])
        XCTAssertEqual(split.focused, "C")
    }

    /// A JSON array of `count` members, T1 to T`count`.
    private func members(_ count: Int) -> String {
        "[" + (1...count).map { "\"T\($0)\"" }.joined(separator: ",") + "]"
    }

    func testADecodedSplitHoldsAtMostTheMostPanes() throws {
        let split = try decode(#"{"members":\#(members(10)),"focused":"T2"}"#)
        XCTAssertEqual(split.members, (1...SplitLayout.maxPanes).map { "T\($0)" })
        XCTAssertEqual(split.focused, "T2")
    }

    func testADecodedFocusThatIsNoLongerAMemberMovesToTheFirstMember() throws {
        XCTAssertEqual(try decode(#"{"members":["A","B"],"focused":"Z"}"#).focused, "A")
        XCTAssertEqual(try decode(#"{"members":\#(members(10)),"focused":"T9"}"#).focused, "T1", "cut off by the cap")
    }

    func testADecodedSplitWithNoFocusKeepsNone() throws {
        XCTAssertNil(try decode(#"{"members":["A","B"]}"#).focused)
    }

    /// Opening a terminal from outside its tab strip (a sidebar row, a notification) shows the
    /// split that holds it, when that split is showing two or more live panes.
    func testOpeningATerminalFindsTheActiveSplitHoldingIt() {
        let splits = ["/a": ProjectSplit(members: ["A1", "A2"]), "/b": ProjectSplit(members: ["B1", "B2", "B3"])]
        let live: [String: Set<String>] = ["/a": ["A1", "A2"], "/b": ["B1", "B3"]]
        let find = { (id: String) in ProjectSplit.project(opening: id, in: splits) { live[$0] ?? [] } }
        XCTAssertEqual(find("A2"), "/a")
        XCTAssertEqual(find("B3"), "/b")
        XCTAssertNil(find("B2"), "a member that isn't live has no pane to open")
        XCTAssertNil(find("C1"), "not in any split")
    }

    func testASplitWithFewerThanTwoLivePanesIsNotOpened() {
        let splits = ["/a": ProjectSplit(members: ["A1", "A2"])]
        XCTAssertNil(ProjectSplit.project(opening: "A1", in: splits) { _ in ["A1"] })
    }

    func testALiveTerminalThatIsNotAMemberOpensNoSplit() {
        let splits = ["/a": ProjectSplit(members: ["A1", "A2"])]
        XCTAssertNil(ProjectSplit.project(opening: "A3", in: splits) { _ in ["A1", "A2", "A3"] })
    }

    /// Which split shows once `selected` is selected, `opened` being what the user opened (nil when
    /// the selection moved by itself).
    func testWhichSplitShowsAfterASelection() {
        let splits = ["/a": ProjectSplit(members: ["A1", "A2"]), "/b": ProjectSplit(members: ["B1", "B2"])]
        let live: [String: Set<String>] = ["/a": ["A1", "A2", "A3"], "/b": ["B1", "B2"]]
        let showing = { (selected: String?, opened: String?, current: String?, fullSize: Bool) in
            ProjectSplit.showing(selected: selected, opened: opened, current: current, fullSize: fullSize,
                                 splits: splits) { live[$0] ?? [] }
        }
        XCTAssertEqual(showing("A1", "A1", nil, false), "/a", "a member opened from the sidebar or a notification shows its split")
        XCTAssertNil(showing("A1", "A1", nil, true), "its own tab chip asked for it full-size")
        XCTAssertEqual(showing("A2", "A2", "/a", false), "/a", "a member of the showing split keeps it")
        XCTAssertEqual(showing("A2", "A2", "/a", true), "/a", "a member of the showing split keeps it")
        XCTAssertEqual(showing("A2", nil, "/a", false), "/a", "kept even when the selection moved by itself")
        XCTAssertEqual(showing("B1", "B1", "/a", false), "/b", "a member of another project's split shows that split")
        XCTAssertNil(showing("A3", "A3", "/a", false), "a non-member leaves the split")
        XCTAssertNil(showing("A1", "GONE", nil, false), "opening something that selected nothing opens no split")
        XCTAssertNil(showing("A1", nil, nil, false), "a selection that moved by itself opens no split")
        XCTAssertNil(showing(nil, "A1", "/a", false))
    }

    // MARK: - The layout

    private func shares(_ tree: SplitTree?) -> [Double] {
        guard case .node(_, _, let shares) = tree else { return [] }
        return shares
    }

    /// `members` laid out as the old grid, with the root divider dragged 60 pt.
    private func sized(_ members: [String], focused: String? = nil) -> ProjectSplit {
        let split = ProjectSplit(members: members, focused: focused)
        let layout = split.layout!.resizing(at: [], divider: 0, by: 60, length: 606, gap: 6)
        return split.resized(SizedSplit(tree: layout), liveIDs: Set(members))!
    }

    func testMembersAreTheLayoutsPanesInReadingOrder() {
        let split = ProjectSplit(layout: SplitTree.leaf("A").inserting("B", onto: "A", edge: .top), focused: "A")
        XCTAssertEqual(split.members, ["B", "A"])
        XCTAssertNil(ProjectSplit().layout)
        XCTAssertEqual(ProjectSplit().members, [])
    }

    /// One large pane on top, two side by side below it, built by dropping.
    func testDropsBuildOneLargePaneOverTwo() throws {
        var split = try ProjectSplit.dropping("B", onto: "A", edge: .bottom, into: nil, splittable: project)
        split = try ProjectSplit.dropping("C", onto: "B", edge: .right, into: split, splittable: project)
        XCTAssertEqual(split.layout, .node(axis: .vertical, children: [
            .leaf("A"), .node(axis: .horizontal, children: [.leaf("B"), .leaf("C")], shares: [0.5, 0.5]),
        ], shares: [0.5, 0.5]))
        XCTAssertEqual(split.focused, "C")
    }

    /// A terminal joining takes its room from the pane it was dropped on; the rest keep their sizes.
    func testATerminalJoiningKeepsTheOtherPanesSizes() throws {
        let split = sized(["A", "B"])
        let joined = try split.adding("C", onto: "B", edge: .bottom)
        XCTAssertEqual(shares(joined.layout), shares(split.layout))
    }

    /// A moved member leaves its node, which collapses if one pane is left, and lands by the target.
    func testAMemberMovingLeavesItsPlaceAndSplitsTheTarget() throws {
        let split = ProjectSplit(layout: SplitTree.leaf("A").inserting("B", onto: "A", edge: .bottom)
            .inserting("C", onto: "B", edge: .right), focused: "A")
        let moved = try split.adding("A", onto: "C", edge: .bottom)
        XCTAssertEqual(moved.layout, .node(axis: .horizontal, children: [
            .leaf("B"), .node(axis: .vertical, children: [.leaf("C"), .leaf("A")], shares: [0.5, 0.5]),
        ], shares: [0.5, 0.5]))
    }

    func testAMemberDroppedOnItselfKeepsTheSplit() throws {
        let split = sized(["A", "B", "C"])
        XCTAssertEqual(try split.adding("B", onto: "B", edge: .left), split)
    }

    func testRemovingAMemberCollapsesItsNodeAndKeepsTheRestsSizes() throws {
        let split = sized(["A", "B", "C"])   // V[H[A, B], C], the rows resized
        let removed = split.removing("B")
        XCTAssertEqual(removed.members, ["A", "C"])
        XCTAssertEqual(removed.layout, .node(axis: .vertical, children: [.leaf("A"), .leaf("C")], shares: shares(split.layout)))
    }

    func testPruningKeepsTheLayoutOfTheMembersLeft() {
        let split = sized(["A", "B", "C"], focused: "B")
        XCTAssertEqual(split.pruned(keeping: ["A", "B", "C", "D"]), split)
        XCTAssertEqual(split.pruned(keeping: ["A", "C"]).layout, split.removing("B").layout)
    }

    func testFocusingKeepsTheLayout() {
        let split = sized(["A", "B", "C"], focused: "A")
        XCTAssertEqual(split.focusing("B").layout, split.layout)
    }

    /// A member that isn't live leaves no hole: the shown layout is pruned to the live members, and the
    /// stored one keeps it for when it is back.
    func testTheShownLayoutLeavesOutMembersThatAreNotLive() {
        let split = sized(["A", "B", "C"])
        XCTAssertEqual(split.liveLayout(in: ["A", "C"]), split.layout?.pruned(to: ["A", "C"]))
        XCTAssertEqual(split.liveLayout(in: ["A", "B", "C"]), split.layout)
        XCTAssertNil(split.liveLayout(in: []))
        XCTAssertEqual(split.members, ["A", "B", "C"])
    }

    /// A layout resized while a member is not live goes back into the stored one, which keeps that member.
    func testResizingWhileAMemberIsNotLiveKeepsIt() throws {
        let split = ProjectSplit(members: ["A", "B", "C"])
        let live: Set<String> = ["A", "C"]
        let shown = try XCTUnwrap(split.liveLayout(in: live)).resizing(at: [], divider: 0, by: 60, length: 606, gap: 6)
        let resized = try XCTUnwrap(split.resized(SizedSplit(tree: shown), liveIDs: live))
        XCTAssertEqual(resized.members, ["A", "B", "C"])
        XCTAssertEqual(resized.liveLayout(in: live), shown)
    }

    /// A layout made before the shown one changed (a pane ended mid-drag) fits nothing on screen.
    func testResizingWithALayoutOfAnotherShapeIsRefused() {
        let split = ProjectSplit(members: ["A", "B", "C"])
        let stale = SplitTree.grid(["A", "B"])!
        XCTAssertNil(split.resized(SizedSplit(tree: stale), liveIDs: ["A", "B", "C"]))
        XCTAssertNotNil(split.resized(SizedSplit(tree: stale), liveIDs: ["A", "B"]), "with C not live, the screen shows A beside B")
    }

    // MARK: - Storing the layout

    func testTheLayoutRoundTripsWithTheSplit() throws {
        let split = sized(["A", "B", "C"], focused: "B")
        XCTAssertEqual(try JSONDecoder().decode(ProjectSplit.self, from: JSONEncoder().encode(split)), split)
    }

    /// The members are stored beside the layout, so an older build still reads the split, as an even grid.
    func testASplitStoresItsMembersAndLayoutButNoSizes() throws {
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(sized(["A", "B"]))) as? [String: Any]
        XCTAssertEqual(object?["members"] as? [String], ["A", "B"])
        XCTAssertNotNil(object?["layout"])
        XCTAssertNil(object?["sizes"])
    }

    /// A split stored by an older build shows the grid it showed there.
    func testASplitStoredWithoutALayoutDecodesAsItsOldGrid() throws {
        XCTAssertEqual(try decode(#"{"members":["A","B","C"],"focused":"A"}"#).layout, SplitTree.grid(["A", "B", "C"]))
    }

    func testOldGridSizesBecomeTheLayoutsShares() throws {
        let split = try decode(#"{"members":["A","B","C"],"sizes":{"paneCount":3,"rows":[0.7,0.3],"columns":[[0.4,0.6],[1]]}}"#)
        XCTAssertEqual(split.layout, .node(axis: .vertical, children: [
            .node(axis: .horizontal, children: [.leaf("A"), .leaf("B")], shares: [0.4, 0.6]), .leaf("C"),
        ], shares: [0.7, 0.3]))
    }

    func testOldSizesMadeForAnotherNumberOfPanesDecodeEven() throws {
        let split = try decode(#"{"members":["A","B","C"],"sizes":{"paneCount":2,"rows":[1],"columns":[[0.4,0.6]]}}"#)
        XCTAssertEqual(split.layout, SplitTree.grid(["A", "B", "C"]))
    }

    func testUnreadableOldSizesDecodeEvenAndKeepTheSplit() throws {
        let bad = [
            #"{"paneCount":2,"rows":[1],"columns":[[0.6,0.6]]}"#,                     // adding up to 1.2
            #"{"paneCount":2,"rows":[1],"columns":[[0,1]]}"#,                          // a share of nothing
            #"{"paneCount":3,"rows":[1],"columns":[[0.5,0.5]]}"#,                      // one row where three panes make two
            #"{"paneCount":3,"rows":[0.5,0.5],"columns":[[0.5,0.5],[0.5,0.5]]}"#,      // the second row holds one pane
        ]
        for sizes in bad {
            let members = sizes.contains(#""paneCount":3"#) ? #"["A","B","C"]"# : #"["A","B"]"#
            let split = try decode(#"{"members":\#(members),"focused":"A","sizes":\#(sizes)}"#)
            XCTAssertEqual(split.focused, "A", sizes)
            XCTAssertEqual(split.layout, SplitTree.grid(split.members), sizes)
        }
    }

    func testRepairingOldMembersEvensTheGrid() throws {
        let split = try decode(#"{"members":["A","B","A"],"sizes":{"paneCount":3,"rows":[0.7,0.3],"columns":[[0.5,0.5],[1]]}}"#)
        XCTAssertEqual(split.members, ["A", "B"])
        XCTAssertEqual(split.layout, SplitTree.grid(["A", "B"]))
    }

    /// The layout written by this build, as JSON, for `layout` and `members`.
    private func stored(_ layout: String, members: String) -> String {
        #"{"members":\#(members),"focused":"A","layout":\#(layout)}"#
    }

    private let column = #"{"axis":"vertical","children":[{"leaf":"A"},{"axis":"horizontal","children":[{"leaf":"B"},{"leaf":"C"}],"shares":[0.3,0.7]}],"shares":[0.6,0.4]}"#

    func testAStoredLayoutIsRead() throws {
        let split = try decode(stored(column, members: #"["A","B","C"]"#))
        XCTAssertEqual(split.layout, .node(axis: .vertical, children: [
            .leaf("A"), .node(axis: .horizontal, children: [.leaf("B"), .leaf("C")], shares: [0.3, 0.7]),
        ], shares: [0.6, 0.4]))
    }

    func testALayoutNamingAPaneTwiceKeepsTheFirst() throws {
        let twice = #"{"axis":"horizontal","children":[{"leaf":"A"},{"leaf":"B"},{"leaf":"A"}],"shares":[0.25,0.25,0.5]}"#
        let split = try decode(stored(twice, members: #"["A","B"]"#))
        XCTAssertEqual(split.layout, .node(axis: .horizontal, children: [.leaf("A"), .leaf("B")], shares: [0.5, 0.5]))
    }

    func testALayoutWithPanesThatAreNotMembersLosesThem() throws {
        let split = try decode(stored(column, members: #"["A","C"]"#))
        XCTAssertEqual(split.members, ["A", "C"])
        XCTAssertEqual(split.layout, .node(axis: .vertical, children: [.leaf("A"), .leaf("C")], shares: [0.6, 0.4]))
    }

    func testALayoutMissingAMemberIsRebuiltAsTheGrid() throws {
        let split = try decode(stored(column, members: #"["A","B","C","D"]"#))
        XCTAssertEqual(split.layout, SplitTree.grid(["A", "B", "C", "D"]))
    }

    func testAnUnreadableLayoutIsRebuiltAsTheGrid() throws {
        let one = #"{"axis":"vertical","children":[{"leaf":"A"}],"shares":[1]}"#
        let split = try decode(stored(one, members: #"["A","B"]"#))
        XCTAssertEqual(split.layout, SplitTree.grid(["A", "B"]))
    }

    func testALayoutPastTheMostPanesKeepsTheFirstMembers() throws {
        let ids = (1...10).map { "T\($0)" }
        let row = #"{"axis":"horizontal","children":["# + ids.map { #"{"leaf":"\#($0)"}"# }.joined(separator: ",")
            + #"],"shares":["# + ids.map { _ in "0.1" }.joined(separator: ",") + "]}"
        let split = try decode(#"{"members":\#(members(10)),"layout":\#(row)}"#)
        XCTAssertEqual(split.members, Array(ids.prefix(SplitLayout.maxPanes)))
    }
}
