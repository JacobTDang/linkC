import XCTest
@testable import LinkCKit

/// What a session's row in the project tree says at rest, and what waits for the pointer or VoiceOver.
final class SidebarRowTextTests: XCTestCase {
    private let since = Date(timeIntervalSince1970: 1_000_000)

    private var idle: SessionRowStatus { SessionRowStatus(format: .age(prefix: "", since: since), tone: .quiet) }
    private var waiting: SessionRowStatus { SessionRowStatus(format: .age(prefix: "", since: since), tone: .attention) }
    private let failed = SessionRowStatus(format: .fixed("error"), tone: .error)
    private let limited = SessionRowStatus(format: .fixed("rate limited"), tone: .error, isRateLimited: true)
    private let subagents = SessionRowStatus(format: .fixed("3 subagents"), tone: .working)

    private func row(_ status: SessionRowStatus, state: SessionState = .ready, role: SessionRole? = nil,
                     label: SessionRole? = nil, adopted: Bool = false) -> SidebarSessionRow {
        SidebarSessionRow(id: "s", agentKind: .claude, title: "Fix the parser", status: status, state: state,
                          adopted: adopted, role: role, label: label)
    }

    // MARK: - The one note at rest

    func testAnIdleRowSaysNothing() {
        XCTAssertEqual(SidebarRowText.note(row(idle)), .none)
    }

    func testARowSaysItsRoleWhateverItIsDoing() {
        for role in SessionRole.allCases {
            XCTAssertEqual(SidebarRowText.note(row(idle, role: role)), .role(role))
            XCTAssertEqual(SidebarRowText.note(row(subagents, role: role)), .role(role))
            XCTAssertEqual(SidebarRowText.note(row(waiting, role: role)), .role(role))
        }
    }

    func testWhatStoppedASessionTakesThePlaceOfItsRole() {
        XCTAssertEqual(SidebarRowText.note(row(failed, state: .error, role: .worker)), .stopped("error"))
        XCTAssertEqual(SidebarRowText.note(row(limited, state: .error, role: .worker)), .stopped("limited"))
    }

    // MARK: - Which titles stand out

    func testOnlyRowsThatDoOrWantSomethingAndTheOpenOneAreBright() {
        for status in [TUIStatus.working, .needsYou, .error, .limited] {
            XCTAssertTrue(SidebarRowText.isBright(status, isSelected: false), status.glyph)
        }
        for status in [TUIStatus.idle, .starting, .shell, .running] {
            XCTAssertFalse(SidebarRowText.isBright(status, isSelected: false), status.glyph)
            XCTAssertTrue(SidebarRowText.isBright(status, isSelected: true), status.glyph)
        }
    }

    // MARK: - What the row no longer shows at rest

    func testTheHelpNamesTheAgentTheTitleTheRoleAndTheSubagents() {
        XCTAssertEqual(SidebarRowText.help(row(idle)), "Claude Code — Fix the parser")
        XCTAssertEqual(SidebarRowText.help(row(idle, adopted: true)), "Claude Code — Fix the parser · started in a terminal")
        XCTAssertEqual(SidebarRowText.help(row(subagents, role: .manager)),
                       "Claude Code — Fix the parser · 3 subagents · manager, started for a task")
        XCTAssertEqual(SidebarRowText.help(row(limited, state: .error, role: .orchestrator, label: .orchestrator)),
                       "Claude Code — Fix the parser · rate limited · labelled orchestrator")
    }

    func testVoiceOverHearsTheStateTheSubagentsAndTheRole() {
        XCTAssertEqual(SidebarRowText.spoken(row(idle)), "idle")
        XCTAssertEqual(SidebarRowText.spoken(row(waiting, role: .orchestrator)), "needs you, orchestrator")
        XCTAssertEqual(SidebarRowText.spoken(row(subagents, role: .manager)), "working, 3 subagents, manager")
        XCTAssertEqual(SidebarRowText.spoken(row(limited, state: .error)), "rate limited")
        XCTAssertEqual(SidebarRowText.spoken(row(failed, state: .error)), "error")
        XCTAssertEqual(SidebarRowText.spoken(row(SessionRowStatus(format: .fixed("starting"), tone: .quiet), state: .starting)),
                       "starting")
    }
}
