import XCTest
@testable import LinkCKit

/// What a mod hears: the session store's changes, and the limit clock, as plain events.
@MainActor
final class ModEventsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func session(_ state: SessionState = .starting, agent: AgentKind = .claude, since: Date? = nil) -> Session {
        Session(id: "S1", cwd: "/work/repo", title: "Fix the login form", state: state,
                stateChangedAt: since ?? t0, agentKind: agent)
    }

    // MARK: - The store reports its changes

    func testTheStoreReportsCreationStateChangesAndRemoval() {
        let store = SessionStore()
        var changes: [(String, SessionChange)] = []
        store.onChange = { changes.append(($0.id, $1)) }

        let created = store.create(cwd: "/work/repo", title: "t", id: "A")
        store.updateState(id: "A", to: .working)
        store.updateState(id: "A", to: .working)   // nothing changed
        _ = store.apply(HookEvent(kind: .stop, linkcSessionId: "A", claudeSessionId: nil, cwd: nil))
        store.remove(id: "A")
        store.remove(id: "A")                      // already gone

        XCTAssertEqual(created.id, "A")
        XCTAssertEqual(changes.map(\.0), ["A", "A", "A", "A"])
        XCTAssertEqual(changes.map(\.1), [.created, .state(from: .starting), .state(from: .working), .removed])
    }

    func testTheSessionHandedToTheCallbackIsAsItIsAfterTheChange() {
        let store = SessionStore()
        var states: [SessionState] = []
        store.onChange = { session, _ in states.append(session.state) }
        store.create(cwd: "/work/repo", title: "t", id: "A")
        store.updateState(id: "A", to: .waitingPermission)
        store.remove(id: "A")
        XCTAssertEqual(states, [.starting, .waitingPermission, .waitingPermission])
    }

    // MARK: - Session events

    func testACreatedSessionStarted() throws {
        let event = try XCTUnwrap(ModEvents.session(session(), change: .created))
        XCTAssertEqual(event.name, .sessionStarted)
        XCTAssertEqual(event.project, "/work/repo")
        XCTAssertEqual(event.payload, .object([
            "id": .string("S1"), "agent": .string("claude"), "title": .string("Fix the login form"), "project": .string("/work/repo"),
        ]))
    }

    func testAStateChangeIntoANewBucketIsWorkingWaitingOrIdle() throws {
        let since = t0.addingTimeInterval(30)
        let working = try XCTUnwrap(ModEvents.session(session(.working, since: since), change: .state(from: .ready)))
        XCTAssertEqual(working.name, .sessionWorking)
        XCTAssertEqual(working.payload, .object([
            "id": .string("S1"), "agent": .string("claude"), "title": .string("Fix the login form"), "project": .string("/work/repo"),
            "since": .string("2027-01-15T08:00:30Z"),
        ]))

        XCTAssertEqual(ModEvents.session(session(.finished), change: .state(from: .working))?.name, .sessionWaiting)
        XCTAssertEqual(ModEvents.session(session(.waitingPermission), change: .state(from: .working))?.name, .sessionWaiting)
        XCTAssertEqual(ModEvents.session(session(.ready), change: .state(from: .working))?.name, .sessionIdle)
    }

    func testAStateChangeWithinOneBucketIsQuiet() {
        XCTAssertNil(ModEvents.session(session(.ready), change: .state(from: .starting)))
        XCTAssertNil(ModEvents.session(session(.waitingIdle), change: .state(from: .finished)))
        XCTAssertNil(ModEvents.session(session(.error), change: .state(from: .waitingPermission)))
    }

    func testASessionEndsOnceWhetherItsStateOrItsRemovalSaysSo() throws {
        XCTAssertEqual(ModEvents.session(session(.ended), change: .state(from: .working))?.name, .sessionEnded)
        XCTAssertNil(ModEvents.session(session(.ended), change: .removed), "its state already said so")
        XCTAssertEqual(try XCTUnwrap(ModEvents.session(session(.working), change: .removed)).name, .sessionEnded)
    }

    // MARK: - Project

    func testProjectSelectedCarriesThePath() {
        let event = ModEvents.projectSelected("/work/repo")
        XCTAssertEqual(event.name, .projectSelected)
        XCTAssertEqual(event.project, "/work/repo")
        XCTAssertEqual(event.payload, .object(["path": .string("/work/repo")]))
    }

    func testProjectSelectedNamesTheProjectTheWayARepoModIsKeyed() {
        let event = ModEvents.projectSelected("/work/repo/../repo/")
        XCTAssertEqual(event.project, "/work/repo", "a repo mod hears only the events whose project is exactly its own")
        XCTAssertEqual(event.payload, .object(["path": .string("/work/repo")]))
    }

    // MARK: - Limits

    func testALimitHitsOnceAndClearsWhenItsTimeComes() throws {
        var tracker = ModLimitTracker()
        let resets = t0.addingTimeInterval(3_600)

        let hit = try XCTUnwrap(tracker.hit(agent: .claude, pool: nil, project: "/work/repo", resetsAt: resets))
        XCTAssertEqual(hit.name, .limitHit)
        XCTAssertEqual(hit.project, "/work/repo")
        XCTAssertEqual(hit.payload, .object(["agent": .string("claude"), "window": .null, "resetsAt": .string("2027-01-15T09:00:00Z")]))

        XCTAssertNil(tracker.hit(agent: .claude, pool: nil, project: "/work/repo", resetsAt: resets), "a limit already live is not news")
        XCTAssertEqual(tracker.cleared(now: t0.addingTimeInterval(3_599)), [])

        let cleared = tracker.cleared(now: t0.addingTimeInterval(3_600))
        XCTAssertEqual(cleared.map(\.name), [.limitCleared])
        XCTAssertEqual(cleared.first?.project, "/work/repo")
        XCTAssertEqual(cleared.first?.payload, hit.payload)
        XCTAssertEqual(tracker.cleared(now: t0.addingTimeInterval(7_200)), [], "it clears once")
    }

    func testAnExtendedLimitClearsLater() throws {
        var tracker = ModLimitTracker()
        _ = tracker.hit(agent: .claude, pool: nil, project: "/work/repo", resetsAt: t0.addingTimeInterval(600))
        XCTAssertNil(tracker.hit(agent: .claude, pool: nil, project: "/work/repo", resetsAt: t0.addingTimeInterval(7_200)))
        XCTAssertEqual(tracker.cleared(now: t0.addingTimeInterval(3_600)), [])
        XCTAssertEqual(tracker.cleared(now: t0.addingTimeInterval(7_200)).count, 1)
    }

    func testPoolsProjectsAndAgentsAreSeparateLimits() throws {
        var tracker = ModLimitTracker()
        let resets = t0.addingTimeInterval(600)
        XCTAssertNotNil(tracker.hit(agent: .agy, pool: "gemini", project: "/work/repo", resetsAt: resets))
        XCTAssertNotNil(tracker.hit(agent: .agy, pool: "claude-gpt", project: "/work/repo", resetsAt: resets))
        XCTAssertNotNil(tracker.hit(agent: .agy, pool: "gemini", project: "/work/other", resetsAt: resets))
        XCTAssertNotNil(tracker.hit(agent: .codex, pool: nil, project: "/work/repo", resetsAt: resets))
        let hit = try XCTUnwrap(tracker.hit(agent: .opencode, pool: "go", project: "/work/repo", resetsAt: resets))
        XCTAssertEqual(hit.payload, .object(["agent": .string("opencode"), "window": .string("go"), "resetsAt": .string("2027-01-15T08:10:00Z")]))
        XCTAssertEqual(tracker.cleared(now: resets).count, 5)
    }
}
