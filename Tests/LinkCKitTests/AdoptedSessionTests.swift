import XCTest
@testable import LinkCKit

/// A session adopted from a terminal the user started an agent in: what marks it, how the store adds
/// and removes it, and that the relay never picks it as an assignee on its own.
@MainActor
final class AdoptedSessionTests: XCTestCase {
    func testASessionIsNotAdoptedByDefault() {
        XCTAssertFalse(Session(id: "S1", cwd: "/tmp/p", title: "p").adoptedTerminal)
        XCTAssertFalse(SessionStore().create(cwd: "/tmp/p", title: "p", id: "S1").adoptedTerminal)
    }

    func testCreatingAnAdoptedSessionKeepsTheShellsIdAndPinsNothing() {
        let store = SessionStore()
        let session = store.create(cwd: "/tmp/p", title: "Codex", id: "SHELL-1", agentKind: .codex, adoptedTerminal: true)
        XCTAssertEqual(store.session(id: "SHELL-1"), session)
        XCTAssertTrue(session.adoptedTerminal)
        XCTAssertEqual(session.agentKind, .codex)
        XCTAssertEqual(session.state, .starting)
        XCTAssertFalse(session.isWorker)
        XCTAssertNil(session.model)
        XCTAssertNil(session.modelTier)
        XCTAssertNil(session.effort)
    }

    func testRemovingAnAdoptedSessionDropsOnlyThatSession() {
        let store = SessionStore()
        store.create(cwd: "/tmp/p", title: "launched", id: "L1")
        store.create(cwd: "/tmp/p", title: "adopted", id: "A1", adoptedTerminal: true)
        XCTAssertTrue(store.removeAdopted(id: "A1"))
        XCTAssertEqual(store.sessions.map(\.id), ["L1"])
    }

    func testRemovingAnAdoptedSessionNeverRemovesALaunchedOne() {
        let store = SessionStore()
        store.create(cwd: "/tmp/p", title: "launched", id: "L1")
        XCTAssertFalse(store.removeAdopted(id: "L1"), "a launched session is closed through its own path")
        XCTAssertNotNil(store.session(id: "L1"))
    }

    func testRemovingAnUnknownAdoptedSessionReportsItWasNotThere() {
        XCTAssertFalse(SessionStore().removeAdopted(id: "ghost"))
    }

    func testAnAdoptedSessionNeverCarriesATaskNoOneAddressedToIt() {
        let adopted = Session(id: "A1", cwd: "/tmp/p", title: "Codex", agentKind: .codex, adoptedTerminal: true)
        let launched = Session(id: "L1", cwd: "/tmp/p", title: "Codex", agentKind: .codex)
        let unpinned = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "a delegated task")
        XCTAssertTrue(launched.canCarry(unpinned), "a launched session of the kind still takes it")
        XCTAssertFalse(adopted.canCarry(unpinned), "an adopted one never does")
    }

    func testAnAdoptedSessionCarriesATaskPinnedToIt() {
        let adopted = Session(id: "A1", cwd: "/tmp/p", title: "Codex", agentKind: .codex, adoptedTerminal: true)
        let pinned = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "yours", targetSessionId: "A1")
        let pinnedElsewhere = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "not yours", targetSessionId: "L1")
        XCTAssertTrue(adopted.canCarry(pinned))
        XCTAssertFalse(adopted.canCarry(pinnedElsewhere))
    }
}
