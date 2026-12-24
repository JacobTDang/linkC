import XCTest
@testable import LinkCKit

/// The left column's sections: the project tree and the inspector's sections, in the order Settings > Layout
/// set, less the hidden ones, each as tall as its rows up to an even share, and the tree in what is left.
final class LeftColumnLayoutTests: XCTestCase {
    private let all: [LeftSection] = [.tree, .session, .usage, .tasks, .repo, .mod("user/progress#inspector#run")]

    func testWithNothingSavedTheSectionsKeepTheirOwnOrder() {
        XCTAssertEqual(LeftColumnLayout.ordered(all, order: []), all)
        XCTAssertEqual(LeftColumnLayout.shown(all, order: [], hidden: []), all)
    }

    func testTheSavedOrderComesFirstAndANewSectionGoesLast() {
        let order = ["repo", "tree", "usage"]
        XCTAssertEqual(LeftColumnLayout.ordered(all, order: order),
                       [.repo, .tree, .usage, .session, .tasks, .mod("user/progress#inspector#run")])
    }

    func testASavedSectionThatIsNotThereNowIsSkipped() {
        XCTAssertEqual(LeftColumnLayout.ordered([.tree, .usage], order: ["mod:user/gone#inspector#x", "usage"]),
                       [.usage, .tree])
    }

    func testHiddenSectionsAreLeftOutButTheTreeNeverIs() {
        XCTAssertEqual(LeftColumnLayout.shown(all, order: [], hidden: ["usage", "mod:user/progress#inspector#run", "tree"]),
                       [.tree, .session, .tasks, .repo])
        XCTAssertFalse(LeftSection.tree.isHidable)
        XCTAssertTrue(LeftSection.usage.isHidable)
        XCTAssertTrue(LeftSection.mod("x").isHidable)
    }

    func testAColumnNobodyChangedLeavesOutTheSessionAndRepoSections() {
        let hidden = LeftSection.hiddenByDefault.map(\.key)
        XCTAssertEqual(hidden, ["session", "repo"])
        XCTAssertEqual(LeftColumnLayout.shown(all, order: [], hidden: hidden),
                       [.tree, .usage, .tasks, .mod("user/progress#inspector#run")])
    }

    func testEachSectionHasAKeyItIsFoundBy() {
        for section in all {
            XCTAssertEqual(LeftSection(key: section.key), section, section.key)
        }
        XCTAssertEqual(LeftSection.repo.key, "repo")
        XCTAssertEqual(LeftSection.mod("user/progress#inspector#run").key, "mod:user/progress#inspector#run")
        XCTAssertNil(LeftSection(key: "nowhere"))
        XCTAssertNil(LeftSection(key: "mod:"))
    }

    func testMovingASectionSwapsItWithItsNeighbour() {
        XCTAssertEqual(LeftColumnLayout.moving(.usage, by: -1, in: all, order: []),
                       ["tree", "usage", "session", "tasks", "repo", "mod:user/progress#inspector#run"])
        XCTAssertEqual(LeftColumnLayout.moving(.tree, by: 1, in: all, order: ["repo", "tree"]).prefix(3),
                       ["repo", "session", "tree"])
    }

    func testMovingPastAnEndChangesNothing() {
        XCTAssertEqual(LeftColumnLayout.moving(.tree, by: -1, in: all, order: []), all.map(\.key))
        XCTAssertEqual(LeftColumnLayout.moving(.mod("user/progress#inspector#run"), by: 1, in: all, order: []),
                       all.map(\.key))
    }

    func testMovingKeepsTheSavedPlaceOfASectionThatIsNotThereNow() {
        let order = LeftColumnLayout.moving(.usage, by: -1, in: [.tree, .usage], order: ["mod:user/gone#inspector#x"])
        XCTAssertEqual(order, ["usage", "tree", "mod:user/gone#inspector#x"])
    }

    func testTheHeightIsDividedEvenlyBetweenTheDividers() {
        // 3 sections, 2 one-point dividers: 298 points to share.
        XCTAssertEqual(ShellLayout.evenShares(of: 300, count: 3, divider: 1), [100, 99, 99])
        XCTAssertEqual(ShellLayout.evenShares(of: 300, count: 1, divider: 1), [300])
        XCTAssertEqual(ShellLayout.evenShares(of: 300, count: 0, divider: 1), [])
    }

    func testTheSharesFillTheHeightExactly() {
        for total in stride(from: CGFloat(0), through: 400, by: 7) {
            for count in 1...6 {
                let shares = ShellLayout.evenShares(of: total, count: count, divider: 1)
                guard total >= CGFloat(count - 1) else { continue }
                XCTAssertEqual(shares.reduce(0, +) + CGFloat(count - 1), total, "\(total) / \(count)")
                XCTAssertLessThanOrEqual((shares.max() ?? 0) - (shares.min() ?? 0), 1)
            }
        }
    }

    func testAColumnShorterThanItsDividersGivesEachSectionNothing() {
        XCTAssertEqual(ShellLayout.evenShares(of: 1, count: 3, divider: 1), [0, 0, 0])
    }

    // MARK: - The left column's heights

    func testASectionTakesItsOwnHeightAndTheTreeTheRest() {
        XCTAssertEqual(ShellLayout.fittedHeights(of: 800, needs: [nil, 130]), [670, 130])
        XCTAssertEqual(ShellLayout.fittedHeights(of: 800, needs: [130, nil, 40]), [130, 630, 40])
        XCTAssertEqual(ShellLayout.fittedHeights(of: 800, needs: [nil]), [800])
        XCTAssertEqual(ShellLayout.fittedHeights(of: 800, needs: []), [])
    }

    func testASectionTallerThanItsEvenShareStopsThere() {
        XCTAssertEqual(ShellLayout.fittedHeights(of: 400, needs: [nil, 900]), [200, 200])
        XCTAssertEqual(ShellLayout.fittedHeights(of: 300, needs: [nil, 900, 900]), [100, 100, 100])
    }

    /// What a short section leaves goes to the ones that want more, evenly.
    func testWhatAShortSectionLeavesIsSharedByTheRest() {
        XCTAssertEqual(ShellLayout.fittedHeights(of: 300, needs: [nil, 40, 900]), [130, 40, 130])
    }

    func testAPartOfAPointIsRoundedUpSoNothingScrollsForIt() {
        XCTAssertEqual(ShellLayout.fittedHeights(of: 800, needs: [nil, 129.2]), [670, 130])
    }

    func testTheHeightsNeverPassTheColumn() {
        for total in stride(from: CGFloat(0), through: 500, by: 7) {
            for needs: [CGFloat?] in [[nil, 130], [130, nil, 90], [nil, 1000, 20, 400]] {
                let heights = ShellLayout.fittedHeights(of: total, needs: needs)
                XCTAssertEqual(heights.reduce(0, +), total, "\(total) for \(needs)")
                XCTAssertTrue(heights.allSatisfy { $0 >= 0 })
            }
        }
    }

    // MARK: - Which sections there are

    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func facts() -> InspectorContent.SessionFacts {
        InspectorContent.SessionFacts(id: "s1", title: "fix the parser", agent: .claude, model: nil, project: "demo",
                                      folder: "~/Projects/demo", state: .ready, tone: .quiet, limited: false,
                                      stateText: "idle 4m", activity: nil)
    }

    func testWithASessionTheColumnHasTheTreeItsHeaderAndEveryInspectorSectionWithSomethingToShow() {
        let content = InspectorContent.session(facts(), cache: nil, usage: [], cap: nil, tasks: [], cards: [],
                                               repoProblem: "git could not tell the repo", now: now)
        XCTAssertEqual(LeftColumnLayout.available(content, mods: ["user/a#inspector#x"]),
                       [.tree, .session, .repo, .mod("user/a#inspector#x")])
    }

    func testWithNoSessionTheColumnHasWhatTheOverviewShows() {
        let usage = [UsageRow(agent: .claude, lines: [UsageLine(window: "5h", percent: 40, figure: "40%", wait: nil, tone: nil, isStale: false, help: "")])]
        let content = InspectorContent.overview(usage: usage, tasks: [], now: now)
        XCTAssertEqual(LeftColumnLayout.available(content, mods: []), [.tree, .usage])
        XCTAssertEqual(LeftColumnLayout.available(.overview(usage: [], tasks: [], now: now), mods: []), [.tree])
    }
}
