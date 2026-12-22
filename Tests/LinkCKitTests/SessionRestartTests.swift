import XCTest
@testable import LinkCKit

/// Which sessions can be restarted, and what is said of those that cannot.
final class SessionRestartTests: XCTestCase {
    private func session(
        _ agent: AgentKind, id: String = "S", cwd: String = "/tmp/a", state: SessionState = .finished,
        conversation: String? = nil, adopted: Bool = false, folder: FolderConversation = .newest
    ) -> Session {
        Session(id: id, cwd: cwd, title: "proj", state: state, claudeSessionId: conversation,
                turnEndedAt: Date(), agentKind: agent, adoptedTerminal: adopted, folderConversation: folder)
    }

    private func decide(
        _ session: Session, others: [Session] = [], launchedAs: AgentKind? = nil, restarting: Bool = false,
        saved: Bool = true, subagents: Int = 0, justTyped: Bool = false
    ) -> SessionRestart {
        SessionRestart.decide(session, among: [session] + others, launchedAs: launchedAs ?? session.agentKind,
                              isRestarting: restarting, conversationSaved: saved, runningSubagents: subagents, justTyped: justTyped)
    }

    private func assertUnavailable(_ state: SessionRestart, _ words: String, line: UInt = #line) {
        guard case .unavailable(let reason) = state else { return XCTFail("\(state)", line: line) }
        XCTAssertTrue(reason.contains(words), reason, line: line)
    }

    func testAnAgentThatReopensByIdNeedsAnIdNoOtherSessionHasOpen() {
        for agent in RelaunchPlan.reopensById {
            XCTAssertEqual(decide(session(agent, conversation: "c1")), .available)
            assertUnavailable(decide(session(agent)), "conversation's id")
            assertUnavailable(decide(session(agent, conversation: "")), "conversation's id")
            assertUnavailable(decide(session(agent, conversation: "c1"), others: [session(agent, id: "T", conversation: "c1")]),
                              "same conversation open")
            XCTAssertEqual(decide(session(agent, conversation: "c1"), others: [session(agent, id: "T", conversation: "c2")]), .available)
            assertUnavailable(decide(session(agent, conversation: "c1"), saved: false), "nothing has been said")
        }
    }

    func testAnAgentThatContinuesTheNewestNeedsTheFolderToItself() {
        for agent in [AgentKind.codex, .agy, .cursor, .grok, .freebuff] {
            XCTAssertEqual(decide(session(agent)), .available)
            assertUnavailable(decide(session(agent), others: [session(agent, id: "T")]), "is open in this folder")
            XCTAssertEqual(decide(session(agent), others: [session(agent, id: "T", cwd: "/tmp/b")]), .available)
            XCTAssertEqual(decide(session(agent), others: [session(.claude, id: "T")]), .available)
            assertUnavailable(decide(session(agent, folder: .unspoken)), "nothing has been said")
            assertUnavailable(decide(session(agent, folder: .picked)), "own list")
            assertUnavailable(decide(session(agent, folder: .shared)), "was open in this folder")
        }
    }

    /// `/new` or `/resume` typed inside the agent, or a run of it outside linkC, can make another conversation the
    /// newest, and linkC cannot see that. So the item promises the conversation only where linkC names it by id.
    func testTheLabelPromisesTheConversationOnlyWhereItIsReopenedById() {
        for agent in RelaunchPlan.reopensById {
            XCTAssertEqual(SessionRestart.label(for: agent), "Restart, keep conversation")
        }
        XCTAssertEqual(SessionRestart.label(for: .codex), "Restart on Codex's newest conversation here")
        for agent in [AgentKind.agy, .cursor, .grok, .freebuff] {
            XCTAssertEqual(SessionRestart.label(for: agent), "Restart on \(agent.shortName)'s newest conversation here")
        }
    }

    func testKiloAndCrushNeverReopenAConversation() {
        assertUnavailable(decide(session(.kilo)), "cannot reopen a Kilo conversation")
        assertUnavailable(decide(session(.crush)), "cannot reopen a Crush conversation")
    }

    func testOnlyAnAgentLinkCStartedIsRestarted() {
        XCTAssertEqual(decide(session(.claude, conversation: "c1", adopted: true)), .notOffered)
        XCTAssertEqual(decide(session(.shell)), .notOffered)
        assertUnavailable(decide(session(.claude, conversation: "c1"), launchedAs: .codex), "running inside its Codex")
        assertUnavailable(decide(session(.claude, conversation: "c1"), restarting: true), "restarting now")
        assertUnavailable(decide(session(.claude, state: .ended, conversation: "c1")), "has ended")
    }

    func testABusySessionIsRestartedOnlyByCuttingItOff() {
        XCTAssertEqual(decide(session(.claude, state: .working, conversation: "c1")), .interrupts(.turn))
        XCTAssertEqual(decide(session(.claude, state: .waitingPermission, conversation: "c1")), .interrupts(.question))
        XCTAssertEqual(decide(session(.claude, conversation: "c1"), subagents: 2), .interrupts(.subagents))
        XCTAssertEqual(decide(session(.claude, conversation: "c1"), justTyped: true), .interrupts(.turn))
        XCTAssertEqual(decide(session(.claude, state: .error, conversation: "c1")), .available)
        assertUnavailable(decide(session(.codex, state: .working, folder: .shared)), "was open in this folder")
    }

    @MainActor
    func testASessionThatSharedItsFolderIsMarkedWhenTheOtherLeaves() {
        let store = SessionStore()
        store.create(cwd: "/tmp/a", title: "a", id: "A", agentKind: .codex)
        store.create(cwd: "/tmp/a", title: "b", id: "B", agentKind: .codex)
        store.create(cwd: "/tmp/b", title: "c", id: "C", agentKind: .codex)
        store.create(cwd: "/tmp/a", title: "t", id: "T", agentKind: .codex, adoptedTerminal: true)
        store.create(cwd: "/tmp/a", title: "d", id: "D", agentKind: .agy)
        store.remove(id: "B")
        XCTAssertEqual(store.session(id: "A")?.folderConversation, .shared)
        XCTAssertEqual(store.session(id: "C")?.folderConversation, .unspoken)
        XCTAssertEqual(store.session(id: "D")?.folderConversation, .unspoken)
        store.create(cwd: "/tmp/b", title: "u", id: "U", agentKind: .codex, adoptedTerminal: true)
        store.retypeAdopted(id: "U", to: .claude)
        XCTAssertEqual(store.session(id: "C")?.folderConversation, .shared)
        store.create(cwd: "/tmp/a", title: "e", id: "E", agentKind: .agy)
        store.remove(id: "E", neverRan: true)
        XCTAssertEqual(store.session(id: "D")?.folderConversation, .unspoken, "a launch that failed left no conversation")
    }
}
