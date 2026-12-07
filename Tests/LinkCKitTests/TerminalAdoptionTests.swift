import XCTest
@testable import LinkCKit

/// Which terminals become sessions while an agent runs in them, and which sessions go back to a plain
/// terminal: the reconciler is pure, so the cases are rows and sessions in, a plan out.
final class TerminalAdoptionTests: XCTestCase {
    private func shell(_ id: String, agent: AgentKind?, state: ShellState = .running,
                       cwd: String = "/tmp/proj", title: String = "proj") -> ShellRow {
        ShellRow(id: id, cwd: cwd, title: title, state: state, detectedAgent: agent)
    }

    private func adopted(_ id: String, _ agent: AgentKind) -> Session {
        Session(id: id, cwd: "/tmp/proj", title: agent.shortName, agentKind: agent, adoptedTerminal: true)
    }

    private func launched(_ id: String, _ agent: AgentKind = .claude) -> Session {
        Session(id: id, cwd: "/tmp/proj", title: agent.shortName, agentKind: agent)
    }

    func testARunningTerminalWithAnAgentAndNoSessionIsAdopted() {
        let plan = TerminalAdoption.reconcile(
            shells: [shell("T1", agent: .codex, cwd: "/tmp/work", title: "work")], sessions: [])
        XCTAssertEqual(plan.adopt, [TerminalAdoption.Adoption(id: "T1", cwd: "/tmp/work", title: "work", agent: .codex)])
        XCTAssertTrue(plan.retype.isEmpty)
        XCTAssertTrue(plan.drop.isEmpty)
    }

    func testEveryAgentTerminalIsAdoptedInRowOrder() {
        let plan = TerminalAdoption.reconcile(
            shells: [shell("T2", agent: .claude), shell("T0", agent: nil), shell("T1", agent: .agy)], sessions: [])
        XCTAssertEqual(plan.adopt.map(\.id), ["T2", "T1"])
        XCTAssertEqual(plan.adopt.map(\.agent), [.claude, .agy])
    }

    func testAPlainTerminalIsNotAdopted() {
        XCTAssertEqual(TerminalAdoption.reconcile(shells: [shell("T1", agent: nil)], sessions: []), .init())
    }

    func testATerminalWhoseAgentIsTheShellItselfIsNotAdopted() {
        XCTAssertEqual(TerminalAdoption.reconcile(shells: [shell("T1", agent: .shell)], sessions: []), .init())
    }

    func testAnExitedTerminalIsNotAdoptedWhateverItsLastSampleSaid() {
        let plan = TerminalAdoption.reconcile(shells: [shell("T1", agent: .claude, state: .exited(0))], sessions: [])
        XCTAssertEqual(plan, .init())
    }

    func testATerminalAlreadyAdoptedIsLeftAlone() {
        let plan = TerminalAdoption.reconcile(shells: [shell("T1", agent: .codex)], sessions: [adopted("T1", .codex)])
        XCTAssertEqual(plan, .init())
    }

    func testAnAdoptedSessionWhoseAgentChangedKindIsRetyped() {
        let plan = TerminalAdoption.reconcile(shells: [shell("T1", agent: .opencode)], sessions: [adopted("T1", .claude)])
        XCTAssertEqual(plan.retype, [TerminalAdoption.Retype(id: "T1", agent: .opencode)])
        XCTAssertTrue(plan.adopt.isEmpty)
        XCTAssertTrue(plan.drop.isEmpty)
    }

    func testAnAdoptedSessionIsDroppedWhenItsTerminalRunsNoAgentAnymore() {
        let plan = TerminalAdoption.reconcile(shells: [shell("T1", agent: nil)], sessions: [adopted("T1", .claude)])
        XCTAssertEqual(plan.drop, ["T1"])
        XCTAssertTrue(plan.adopt.isEmpty)
        XCTAssertTrue(plan.retype.isEmpty)
    }

    func testAnAdoptedSessionIsDroppedWhenItsTerminalFallsBackToTheShell() {
        let plan = TerminalAdoption.reconcile(shells: [shell("T1", agent: .shell)], sessions: [adopted("T1", .claude)])
        XCTAssertEqual(plan.drop, ["T1"], "a terminal reading as the shell has no agent to stand for")
        XCTAssertTrue(plan.retype.isEmpty)
    }

    func testAnAdoptedSessionIsDroppedWhenItsTerminalHasExited() {
        let plan = TerminalAdoption.reconcile(
            shells: [shell("T1", agent: .claude, state: .exited(1))], sessions: [adopted("T1", .claude)])
        XCTAssertEqual(plan.drop, ["T1"])
        XCTAssertTrue(plan.retype.isEmpty)
    }

    func testAnAdoptedSessionIsDroppedWhenItsTerminalIsGone() {
        let plan = TerminalAdoption.reconcile(shells: [], sessions: [adopted("T1", .claude)])
        XCTAssertEqual(plan.drop, ["T1"])
    }

    func testALaunchedSessionIsNeverTouched() {
        // Not in the rows at all, as every launched session is: it is not dropped for lacking a terminal row.
        let plan = TerminalAdoption.reconcile(shells: [], sessions: [launched("L1"), launched("L2", .codex)])
        XCTAssertEqual(plan, .init())
    }

    func testALaunchedSessionDoesNotKeepAnUnrelatedTerminalFromBeingAdopted() {
        let plan = TerminalAdoption.reconcile(shells: [shell("T1", agent: .claude)], sessions: [launched("L1")])
        XCTAssertEqual(plan.adopt.map(\.id), ["T1"])
    }

    func testASessionThatIsNotAdoptedIsNeitherRetypedNorDroppedNorAdoptedOver() {
        // Same id as a terminal row, which never happens by construction; the session is not ours to move.
        for agent in [AgentKind?.none, .codex, .claude, .shell] {
            let plan = TerminalAdoption.reconcile(shells: [shell("X", agent: agent)], sessions: [launched("X")])
            XCTAssertEqual(plan, .init(), "a launched session answering to a terminal row, agent \(String(describing: agent))")
        }
    }

    func testOneTickCanAdoptRetypeAndDropTogether() {
        let plan = TerminalAdoption.reconcile(
            shells: [shell("N", agent: .codex), shell("R", agent: .agy), shell("D", agent: nil), shell("K", agent: .claude)],
            sessions: [adopted("R", .claude), adopted("D", .claude), adopted("K", .claude), adopted("GONE", .codex),
                       launched("L1")])
        XCTAssertEqual(plan.adopt.map(\.id), ["N"])
        XCTAssertEqual(plan.retype, [TerminalAdoption.Retype(id: "R", agent: .agy)])
        XCTAssertEqual(plan.drop, ["D", "GONE"])
    }

    // MARK: - one row per terminal

    func testAnAdoptedTerminalIsNotListedAsATerminal() {
        let shells = [shell("T1", agent: .claude), shell("T2", agent: nil), shell("T3", agent: .codex)]
        let visible = TerminalAdoption.visible(shells: shells, sessions: [adopted("T1", .claude), adopted("T3", .codex)])
        XCTAssertEqual(visible.map(\.id), ["T2"])
    }

    func testTheTerminalsThatAreNotAdoptedKeepTheirOrder() {
        let shells = [shell("T3", agent: nil), shell("T1", agent: .claude), shell("T2", agent: nil), shell("T0", agent: nil)]
        XCTAssertEqual(TerminalAdoption.visible(shells: shells, sessions: [adopted("T1", .claude)]).map(\.id), ["T3", "T2", "T0"])
    }

    func testATerminalIsListedAgainOnceItsSessionGoes() {
        let shells = [shell("T1", agent: nil)]
        XCTAssertEqual(TerminalAdoption.visible(shells: shells, sessions: []).map(\.id), ["T1"])
    }

    func testASessionThatIsNotAdoptedDoesNotHideATerminal() {
        // Only an adopted session is its terminal's row; a launched session of that id (which cannot happen) is not.
        XCTAssertEqual(TerminalAdoption.visible(shells: [shell("X", agent: .claude)], sessions: [launched("X")]).map(\.id), ["X"])
    }

    func testAnAdoptedSessionOfAnotherIdHidesNothing() {
        XCTAssertEqual(TerminalAdoption.visible(shells: [shell("T1", agent: nil)], sessions: [adopted("T9", .codex)]).map(\.id), ["T1"])
    }
}

/// What an adopted Claude's session reads as, from the status Claude keeps in `~/.claude/sessions`.
final class AdoptedClaudeStateTests: XCTestCase {
    private func activity(_ state: TerminalAgentActivity.State) -> TerminalAgentActivity {
        TerminalAgentActivity(state: state, waitingFor: state == .waiting ? "dialog open" : nil, since: Date())
    }

    func testBusyIsWorkingFromAnyStateButEnded() {
        for current in SessionState.allCases where current != .ended {
            XCTAssertEqual(AdoptedClaudeState.state(for: activity(.working), current: current), .working, "\(current)")
        }
    }

    func testBusyDoesNotRaiseAnEndedSession() {
        XCTAssertEqual(AdoptedClaudeState.state(for: activity(.working), current: .ended), .ended)
    }

    func testWaitingIsAPermissionWaitFromAnyState() {
        for current in SessionState.allCases {
            XCTAssertEqual(AdoptedClaudeState.state(for: activity(.waiting), current: current), .waitingPermission,
                           "\(current)")
        }
    }

    func testIdleAfterATurnIsAFinishedTurn() {
        XCTAssertEqual(AdoptedClaudeState.state(for: activity(.idle), current: .working), .finished)
        XCTAssertEqual(AdoptedClaudeState.state(for: activity(.idle), current: .waitingPermission), .finished)
    }

    func testIdleBeforeAnyTurnIsReady() {
        XCTAssertEqual(AdoptedClaudeState.state(for: activity(.idle), current: .starting), .ready)
    }

    func testIdleKeepsAStateThatAlreadyReadsAsIdle() {
        for current in [SessionState.ready, .finished, .waitingIdle, .error, .ended] {
            XCTAssertEqual(AdoptedClaudeState.state(for: activity(.idle), current: current), current, "\(current)")
        }
    }

    func testNoActivityLeavesTheStateAsItIs() {
        for current in SessionState.allCases {
            XCTAssertEqual(AdoptedClaudeState.state(for: nil, current: current), current, "\(current)")
        }
    }
}
