import XCTest
@testable import LinkCKit

final class WorkerReaperTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func session(
        _ id: String, _ state: SessionState, idleFor minutes: Double, worker: Bool = true,
        agent: AgentKind = .codex, tier: ModelTier? = nil
    ) -> Session {
        Session(
            id: id, cwd: "/p", title: "p", state: state,
            stateChangedAt: now.addingTimeInterval(-minutes * 60), agentKind: agent,
            modelTier: tier, isWorker: worker)
    }

    /// A task assigned to `assignee`, in `state`, that reached that state `endedAgo` seconds ago.
    private func task(
        _ state: TaskState, assignee: String?, endedAgo seconds: TimeInterval = 0,
        to agent: AgentKind = .codex, tier: ModelTier? = nil, from sessionId: String? = nil
    ) -> TaskRecord {
        let ended = now.addingTimeInterval(-seconds)
        return TaskRecord(
            fromAgent: .claude, fromSessionId: sessionId, tier: tier, toAgent: agent,
            assigneeSessionId: assignee, prompt: "p", state: state,
            createdAt: now.addingTimeInterval(-3600), finishedAt: state.isOpen ? nil : ended)
    }

    /// `typed` is when linkC last typed into each session, in seconds before `now`.
    /// `subagents` is how many each session runs now, by id; `subagentsEnded` is when each one's last
    /// subagent ended, in seconds before `now`.
    private func closable(
        _ sessions: [Session], tasks: [TaskRecord] = [], typed: [String: TimeInterval] = [:],
        subagents: [String: Int] = [:], subagentsEnded: [String: TimeInterval] = [:],
        limited: Set<String> = []
    ) -> [String] {
        WorkerReaper.closable(
            sessions: sessions, tasks: tasks, lastTypedAt: typed.mapValues { now.addingTimeInterval(-$0) },
            subagents: { subagents[$0.id] ?? 0 },
            subagentsEndedAt: subagentsEnded.mapValues { now.addingTimeInterval(-$0) }, limited: limited, now: now)
    }

    // MARK: - A worker a usage limit stopped

    /// A task queued for that one worker is still to be typed into it once the limit ends; closing the
    /// worker would fail the task.
    func testALimitedWorkerWithATaskQueuedForItStaysOpen() {
        let queued = TaskRecord(
            fromAgent: .claude, toAgent: .codex, prompt: "p", state: .queued,
            createdAt: now.addingTimeInterval(-3600), targetSessionId: "W")
        XCTAssertEqual(closable([session("W", .error, idleFor: 60)], tasks: [queued], limited: ["W"]), [])
    }

    /// Its task over, a limited worker closes when asked: it is stopped at a limit, not busy.
    func testALimitedWorkerWhoseTaskEndedClosesOnRequest() {
        XCTAssertEqual(decide(task: task(.done, assignee: "W"), session: session("W", .error, idleFor: 1), limited: true),
                       .close(sessionId: "W"))
    }

    /// linkC leaves a worker in `.error` when its agent hits a usage limit. Once the task it held has
    /// ended (moved to another agent, or cancelled) nothing is left for it to do, so it closes like an
    /// idle worker; it would otherwise sit at the limit banner until the limit ends.
    func testALimitedWorkerWhoseTaskEndedIsClosedAfterTheCompletionGrace() {
        let tasks = [task(.cancelled, assignee: "W", endedAgo: 61)]
        XCTAssertEqual(closable([session("W", .error, idleFor: 2)], tasks: tasks, limited: ["W"]), ["W"])
    }

    func testALimitedWorkerKeepsTheCompletionGrace() {
        let tasks = [task(.cancelled, assignee: "W", endedAgo: 30)]
        XCTAssertEqual(closable([session("W", .error, idleFor: 0.5)], tasks: tasks, limited: ["W"]), [])
    }

    /// With no task at all it waits out the same ten-minute backstop as any idle worker.
    func testALimitedWorkerWithNoTaskIsClosedAfterTheIdleBackstop() {
        XCTAssertEqual(closable([session("W", .error, idleFor: 9)], limited: ["W"]), [])
        XCTAssertEqual(closable([session("W", .error, idleFor: 10)], limited: ["W"]), ["W"])
    }

    /// A task that stays with its limited worker (it names a model, so it is never moved) is open work:
    /// the worker carries on when the limit ends.
    func testALimitedWorkerStillHoldingAnOpenTaskIsKept() {
        let tasks = [task(.started, assignee: "W")]
        XCTAssertEqual(closable([session("W", .error, idleFor: 60)], tasks: tasks, limited: ["W"]), [])
    }

    /// A worker that delegated a task is waiting for its report, limit or not.
    func testALimitedWorkerWaitingOnATaskItDelegatedIsKept() {
        let tasks = [task(.started, assignee: "X", from: "W")]
        XCTAssertEqual(closable([session("W", .error, idleFor: 60)], tasks: tasks, limited: ["W"]), [])
    }

    /// Only a session linkC itself stopped for a limit counts: an error from anything else is not idle.
    func testAWorkerInErrorThatNoLimitStoppedIsKept() {
        let tasks = [task(.cancelled, assignee: "W", endedAgo: 600)]
        XCTAssertEqual(closable([session("W", .error, idleFor: 60)], tasks: tasks, limited: []), [])
    }

    func testASessionTheUserOwnsIsKeptEvenAtALimit() {
        XCTAssertEqual(closable([session("W", .error, idleFor: 60, worker: false)], limited: ["W"]), [])
    }

    /// The mark is the limit's, not the state's: a worker that carries on working is not closed.
    func testALimitedWorkerThatIsWorkingAgainIsKept() {
        XCTAssertEqual(closable([session("W", .working, idleFor: 60)], limited: ["W"]), [])
    }

    // MARK: - The idle backstop

    func testAWorkerIdlePastTheGraceIsClosed() {
        for state in [SessionState.ready, .finished, .waitingIdle] {
            XCTAssertEqual(closable([session("W", state, idleFor: 10)]), ["W"], "\(state)")
        }
    }

    func testAWorkerInsideTheGraceIsKept() {
        XCTAssertEqual(closable([session("W", .finished, idleFor: 9)]), [])
    }

    func testAWorkerThatIsNotIdleIsKept() {
        for state in [SessionState.starting, .working, .waitingPermission, .error] {
            XCTAssertEqual(closable([session("W", state, idleFor: 60)]), [], "\(state)")
        }
    }

    /// A worker whose own turn ended while its subagents still run is at work, not idle: it is kept
    /// however long it has sat, and closed as before once they are gone.
    func testAWorkerWhoseSubagentsStillRunIsKeptPastTheIdleBackstop() {
        for state in [SessionState.ready, .finished, .waitingIdle] {
            let worker = session("W", state, idleFor: 60)
            XCTAssertEqual(closable([worker], subagents: ["W": 2]), [], "\(state)")
            XCTAssertEqual(closable([worker], subagents: ["W": 0]), ["W"], "\(state): the count at zero closes it again")
        }
    }

    func testAWorkerWhoseSubagentsStillRunIsKeptPastTheCompletionGrace() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        let worker = session("W", .finished, idleFor: 2)
        XCTAssertEqual(closable([worker], tasks: tasks, subagents: ["W": 1]), [])
        XCTAssertEqual(closable([worker], tasks: tasks, subagents: ["W": 0]), ["W"])
    }

    /// A worker usually resumes its own turn right after its subagents finish, so a sweep landing in
    /// that gap must not reap it: its idle time counts from the moment the count reached zero, however
    /// long it sat before, and it gets the full grace again.
    func testAWorkerWhoseSubagentsJustEndedGetsTheFullIdleGraceFromThatMoment() {
        let worker = session("W", .finished, idleFor: 60)
        XCTAssertEqual(closable([worker], subagents: ["W": 2]), [], "two running: kept")
        XCTAssertEqual(closable([worker], subagents: ["W": 0], subagentsEnded: ["W": 1]), [], "just dropped to zero: kept")
        XCTAssertEqual(closable([worker], subagents: ["W": 0], subagentsEnded: ["W": 9 * 60]), [], "9 minutes after the drop: kept")
        XCTAssertEqual(closable([worker], subagents: ["W": 0], subagentsEnded: ["W": 10 * 60]), ["W"], "the grace has run out from the drop")
    }

    /// The completion grace counts from the drop too: a worker whose task ended long ago is not closed a
    /// moment after its subagents did.
    func testTheCompletionGraceCountsFromTheDropToo() {
        let tasks = [task(.done, assignee: "W", endedAgo: 600)]
        let worker = session("W", .finished, idleFor: 5)
        XCTAssertEqual(closable([worker], tasks: tasks, subagentsEnded: ["W": 30]), [])
        XCTAssertEqual(closable([worker], tasks: tasks, subagentsEnded: ["W": 60]), ["W"])
    }

    /// An ordinary idle worker keeps today's timing, whatever else is known: no drop, another worker's
    /// drop, or a drop from before its own turn ended.
    func testAnOrdinaryIdleWorkerKeepsItsTiming() {
        XCTAssertEqual(closable([session("W", .finished, idleFor: 10)]), ["W"])
        XCTAssertEqual(closable([session("W", .finished, idleFor: 9)]), [])
        let both = [session("W", .finished, idleFor: 10), session("X", .finished, idleFor: 10)]
        XCTAssertEqual(closable(both, subagentsEnded: ["X": 1]), ["W"], "another worker's drop keeps nothing")
        XCTAssertEqual(closable([session("W", .finished, idleFor: 10)], subagentsEnded: ["W": 5 * 3600]), ["W"],
                       "a drop from before its own turn ended counts for nothing")
        XCTAssertEqual(closable([session("W", .finished, idleFor: 9)], subagentsEnded: ["W": 5 * 3600]), [])
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks, subagentsEnded: ["W": 5 * 3600]), ["W"])
    }

    /// The count is the worker's own: another worker's subagents keep nothing.
    func testAnotherWorkersSubagentsDoNotKeepThisOne() {
        let sessions = [session("W", .finished, idleFor: 60), session("X", .finished, idleFor: 60)]
        XCTAssertEqual(closable(sessions, subagents: ["X": 3]), ["W"])
    }

    func testAWorkerHoldingATaskIsKept() {
        XCTAssertEqual(
            closable([session("W", .finished, idleFor: 60)], tasks: [task(.started, assignee: "W")]), [])
    }

    func testTheUsersSessionIsNeverClosed() {
        XCTAssertEqual(closable([session("U", .finished, idleFor: 600, worker: false)]), [])
    }

    func testTheGraceIsTenMinutes() {
        XCTAssertEqual(WorkerReaper.idleGrace, 600)
    }

    // MARK: - Close on completion

    func testTheCompletionGraceIsSixtySeconds() {
        XCTAssertEqual(WorkerReaper.completionGrace, 60)
    }

    func testAWorkerIsClosedAMinuteAfterEachFinalStateOfItsTask() {
        for state in [TaskState.done, .failed, .cancelled, .expired] {
            let tasks = [task(state, assignee: "W", endedAgo: 61)]
            XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), ["W"], "\(state)")
        }
    }

    func testAWorkerInsideTheCompletionGraceIsKept() {
        for state in [TaskState.done, .failed, .cancelled, .expired] {
            let tasks = [task(state, assignee: "W", endedAgo: 59)]
            XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), [], "\(state)")
        }
    }

    func testAnOpenTaskDoesNotStartTheCompletionGrace() {
        for state in [TaskState.delivered, .started, .reported] {
            let tasks = [task(state, assignee: "W")]
            XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), [], "\(state)")
        }
    }

    func testAWorkerStillHoldingAnotherOpenTaskIsKeptAfterOneEnds() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120), task(.started, assignee: "W")]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), [])
    }

    func testTheCompletionGraceRunsFromTheLatestFinishedTask() {
        let tasks = [task(.done, assignee: "W", endedAgo: 600), task(.done, assignee: "W", endedAgo: 10)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), [])
    }

    func testAFinishedWorkerThatIsNotIdleIsKept() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        for state in [SessionState.starting, .working, .waitingPermission, .error] {
            XCTAssertEqual(closable([session("W", state, idleFor: 2)], tasks: tasks), [], "\(state)")
        }
    }

    func testTheUsersSessionIsNotClosedWhenATaskItCarriedEnds() {
        let tasks = [task(.done, assignee: "U", endedAgo: 120)]
        XCTAssertEqual(closable([session("U", .finished, idleFor: 2, worker: false)], tasks: tasks), [])
    }

    func testAnEndedTaskOfAnotherSessionDoesNotCloseThisWorker() {
        let tasks = [task(.done, assignee: "other", endedAgo: 120)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), [])
    }

    // MARK: - Only after a whole grace of quiet

    /// A worker that looked busy a moment ago is not one that has finished, however long ago its
    /// task ended: a peer note or a lapsed lease can leave it working after the task is over,
    /// and a screen read can call a long tool call a turn end.
    func testAWorkerThatWentIdleInsideTheGraceIsKeptEvenThoughItsTaskEndedLongAgo() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 1.0 / 60)], tasks: tasks), [])
        XCTAssertEqual(closable([session("W", .finished, idleFor: 59.0 / 60)], tasks: tasks), [])
    }

    func testAWorkerIsClosedOnceItHasBeenIdleForTheWholeGrace() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 61.0 / 60)], tasks: tasks), ["W"])
    }

    func testAWorkerTypedIntoAfterItsTaskEndedIsLeftToTheIdleBackstop() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        XCTAssertEqual(
            closable([session("W", .finished, idleFor: 5)], tasks: tasks, typed: ["W": 30]), [],
            "a note typed in after the task ended: it may be acting on it, and its idle reading predates it")
    }

    func testTypingBeforeTheTaskEndedDoesNotKeepTheWorker() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 5)], tasks: tasks, typed: ["W": 300]), ["W"])
    }

    func testTypingIntoAnotherSessionDoesNotKeepThisWorker() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 5)], tasks: tasks, typed: ["other": 30]), ["W"])
    }

    func testTypingRestartsTheIdleBackstop() {
        XCTAssertEqual(closable([session("W", .finished, idleFor: 11)], typed: ["W": 2 * 60]), [], "typed 2 min ago")
        XCTAssertEqual(closable([session("W", .finished, idleFor: 11)], typed: ["W": 10 * 60 + 1]), ["W"])
    }

    func testATaskWithoutAFinishTimeCountsFromItsCreation() {
        var ended = task(.cancelled, assignee: "W")
        ended.finishedAt = nil
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: [ended]), ["W"])
    }

    // MARK: - A follow-up reuses the worker

    func testAWorkerThatAQueuedTaskCouldTakeIsKeptInsteadOfClosed() {
        let ended = task(.done, assignee: "W", endedAgo: 120)
        for state in [TaskState.queued, .gating] {
            let followUp = task(state, assignee: nil)
            XCTAssertEqual(
                closable([session("W", .finished, idleFor: 2)], tasks: [ended, followUp]), [], "\(state)")
        }
    }

    func testAQueuedTaskForAnotherAgentKindDoesNotKeepTheWorker() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120), task(.queued, assignee: nil, to: .claude)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), ["W"])
    }

    func testAQueuedTaskForAnotherTierDoesNotKeepTheWorker() {
        let tasks = [
            task(.done, assignee: "W", endedAgo: 120),
            task(.queued, assignee: nil, tier: .deep)
        ]
        XCTAssertEqual(
            closable([session("W", .finished, idleFor: 2, tier: .light)], tasks: tasks), ["W"])
        XCTAssertEqual(
            closable([session("W", .finished, idleFor: 2, tier: .deep)], tasks: tasks), [])
    }

    // MARK: - A worker waiting on a task it delegated

    /// Its own task is over, but the report of the task it handed on comes back to it: close it and
    /// that notice falls to any session of the delegating kind, possibly the user's.
    func testAWorkerWaitingOnATaskItDelegatedIsKept() {
        let ended = task(.done, assignee: "W", endedAgo: 120)
        let delegated: [(TaskState, String?)] = [
            (.gating, nil), (.queued, nil), (.delivered, "X"), (.started, "X"), (.reported, "X")
        ]
        for (state, assignee) in delegated {
            let sub = task(state, assignee: assignee, from: "W")
            XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: [ended, sub]), [], "\(state)")
            XCTAssertEqual(closable([session("W", .finished, idleFor: 60)], tasks: [ended, sub]), [], "\(state), past the backstop")
        }
    }

    func testAWorkerWhoseDelegatedTaskEndedIsClosed() {
        let ended = task(.done, assignee: "W", endedAgo: 120)
        for state in [TaskState.done, .failed, .cancelled, .expired] {
            let sub = task(state, assignee: "X", endedAgo: 90, from: "W")
            XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: [ended, sub]), ["W"], "\(state)")
        }
    }

    func testATaskAnotherSessionDelegatedDoesNotKeepThisWorker() {
        let tasks = [task(.done, assignee: "W", endedAgo: 120), task(.started, assignee: "X", from: "other")]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), ["W"])
    }

    func testAQueuedTaskDoesNotKeepAWorkerPastTheIdleBackstop() {
        let tasks = [task(.queued, assignee: nil)]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 10)], tasks: tasks), ["W"])
    }

    // MARK: - Close requests

    /// `typed` is when linkC last typed into the session, in seconds before `now`.
    private func decide(
        _ by: CloseRequest.Requester = .delegator, task: TaskRecord? = nil, among: [TaskRecord] = [],
        session: Session?, onScreen: Bool = false, typed: TimeInterval? = nil, subagents: Int = 0,
        limited: Bool = false
    ) -> CloseDecision {
        let asked = task ?? self.task(.reported, assignee: "W")
        return WorkerReaper.decision(
            for: CloseRequest(by: by), task: asked, among: [asked] + among, session: session, onScreen: onScreen,
            lastTypedAt: typed.map { now.addingTimeInterval(-$0) }, subagents: subagents, limited: limited)
    }

    /// A worker busy in its own turn is refused with the old words, which do not mention subagents.
    func testARequestWhileTheWorkerIsBusyKeepsItsReason() {
        guard case .refuse(let reason) = decide(.delegator, session: session("W", .working, idleFor: 0), subagents: 2) else {
            return XCTFail("a working worker must be refused")
        }
        XCTAssertTrue(reason.contains("still working or waiting on a prompt"), reason)
        XCTAssertFalse(reason.contains("subagent"), reason)
    }

    func testAnIdleWorkerIsClosedOnRequest() {
        for state in [SessionState.ready, .finished, .waitingIdle] {
            for by in [CloseRequest.Requester.delegator, .worker] {
                XCTAssertEqual(
                    decide(by, session: session("W", state, idleFor: 0)), .close(sessionId: "W"), "\(state) \(by)")
            }
        }
    }

    /// A worker running subagents is busy, whoever asks: the delegator is refused and the worker's own
    /// request waits; with none running it closes.
    func testARequestWhileSubagentsStillRunIsRefusedOrWaits() {
        let worker = session("W", .finished, idleFor: 0)
        guard case .refuse(let reason) = decide(.delegator, session: worker, subagents: 2) else {
            return XCTFail("a worker running subagents must not be closed for the delegator")
        }
        XCTAssertTrue(reason.contains("not idle"), reason)
        XCTAssertTrue(reason.contains("still running 2 subagents"), reason)
        XCTAssertTrue(reason.contains("closes by itself once they end"), reason)
        XCTAssertFalse(reason.contains("waiting on a prompt"), "it names what holds the worker, not what might: \(reason)")
        guard case .refuse(let one) = decide(.delegator, session: worker, subagents: 1) else { return XCTFail("refused") }
        XCTAssertTrue(one.contains("still running 1 subagent,"), one)
        XCTAssertEqual(decide(.worker, session: worker, subagents: 2), .wait)
        XCTAssertEqual(decide(.delegator, session: worker, subagents: 0), .close(sessionId: "W"))
        XCTAssertEqual(decide(.worker, session: worker, subagents: 0), .close(sessionId: "W"))
    }

    func testARequestClosesAWorkerWithoutWaitingOutAGrace() {
        let ended = task(.done, assignee: "W", endedAgo: 1)
        XCTAssertEqual(
            decide(task: ended, session: session("W", .finished, idleFor: 0)), .close(sessionId: "W"))
    }

    func testARequestIsRefusedForASessionTheUserOpened() {
        guard case .refuse(let reason) = decide(session: session("W", .finished, idleFor: 0, worker: false)) else {
            return XCTFail("a user-opened session must be refused")
        }
        XCTAssertTrue(reason.contains("not a worker linkC launched"), reason)
    }

    func testARequestIsRefusedForTheSessionOnScreen() {
        guard case .refuse(let reason) = decide(session: session("W", .finished, idleFor: 0), onScreen: true) else {
            return XCTFail("the session on screen must be refused")
        }
        XCTAssertTrue(reason.contains("on screen"), reason)
    }

    func testTheDelegatorsRequestIsRefusedWhileTheWorkerIsBusy() {
        for state in [SessionState.starting, .working, .waitingPermission, .error] {
            guard case .refuse(let reason) = decide(.delegator, session: session("W", state, idleFor: 0)) else {
                return XCTFail("\(state) must be refused")
            }
            XCTAssertTrue(reason.contains("idle"), reason)
        }
    }

    func testTheWorkersOwnRequestWaitsForItsTurnToEnd() {
        for state in [SessionState.starting, .working, .waitingPermission, .error] {
            XCTAssertEqual(decide(.worker, session: session("W", state, idleFor: 0)), .wait, "\(state)")
        }
    }

    /// linkC types only into a session that reads as idle, so what it typed is not yet reflected
    /// in the reading: the worker may be acting on it.
    func testARequestIsRefusedForASessionTypedIntoAfterItsTaskEnded() {
        let ended = task(.done, assignee: "W", endedAgo: 120)
        let idle = session("W", .finished, idleFor: 5)
        guard case .refuse(let reason) = decide(.delegator, task: ended, session: idle, typed: 30) else {
            return XCTFail("a session typed into after its task ended must be refused")
        }
        XCTAssertTrue(reason.contains("typed"), reason)
        XCTAssertEqual(decide(.worker, task: ended, session: idle, typed: 30), .wait)
    }

    func testARequestOnAReportedTaskIsRefusedWhileTheIdleReadingIsOlderThanTheTyping() {
        let idle = session("W", .finished, idleFor: 1)
        guard case .refuse = decide(.delegator, session: idle, typed: 10) else {
            return XCTFail("typed into after it last went idle: the reading is stale")
        }
        XCTAssertEqual(decide(.worker, session: idle, typed: 10), .wait)
        XCTAssertEqual(decide(.delegator, session: idle, typed: 300), .close(sessionId: "W"), "typed before it went idle")
    }

    /// The frame that delivered a later task is typed after an earlier one ended, and says nothing
    /// about it.
    func testARequestIgnoresTheFrameThatDeliveredALaterTaskThatEndedToo() {
        let first = task(.done, assignee: "W", endedAgo: 600)
        let second = task(.done, assignee: "W", endedAgo: 120)
        XCTAssertEqual(
            decide(task: first, among: [second], session: session("W", .finished, idleFor: 5), typed: 300),
            .close(sessionId: "W"))
    }

    func testARequestIgnoresTypingThatCameBeforeTheTaskEnded() {
        let ended = task(.done, assignee: "W", endedAgo: 120)
        XCTAssertEqual(
            decide(task: ended, session: session("W", .finished, idleFor: 5), typed: 300), .close(sessionId: "W"))
    }

    func testARequestIsRefusedWhileTheWorkerHoldsAnotherOpenTask() {
        let other = task(.started, assignee: "W")
        guard case .refuse(let reason) = decide(among: [other], session: session("W", .finished, idleFor: 0)) else {
            return XCTFail("another open task must refuse")
        }
        XCTAssertTrue(reason.contains(other.shortId), reason)
    }

    func testARequestIsRefusedWhileTheWorkerWaitsOnATaskItDelegated() {
        let delegated = task(.started, assignee: "X", from: "W")
        guard case .refuse(let reason) = decide(among: [delegated], session: session("W", .finished, idleFor: 5)) else {
            return XCTFail("a delegated open task must refuse")
        }
        XCTAssertTrue(reason.contains(delegated.shortId), reason)
        XCTAssertTrue(reason.contains("delegated"), reason)
    }

    func testARequestOnATaskStillRunningIsRefused() {
        let running = task(.started, assignee: "W")
        guard case .refuse = decide(task: running, session: session("W", .finished, idleFor: 0)) else {
            return XCTFail("a running task must refuse")
        }
    }

    func testARequestForASessionThatIsGoneIsAlreadyDone() {
        XCTAssertEqual(decide(session: nil), .alreadyClosed)
        XCTAssertEqual(decide(.worker, among: [task(.started, assignee: "W")], session: nil), .alreadyClosed)
    }

    func testARequestOnATaskNeverDeliveredIsRefused() {
        guard case .refuse = decide(task: task(.queued, assignee: nil), session: nil) else {
            return XCTFail("an undelivered task has no worker")
        }
    }

    // MARK: - Close requests on a cancelled task

    /// Cancelling only queues a stop notice, and linkC types into a session only once it is idle, so a
    /// worker busy on the cancelled task never reads it. The delegator who cancelled and then asks to
    /// close is stopping that work, so a busy worker is closed rather than refused for being busy.
    func testTheDelegatorsRequestClosesAWorkerStillBusyOnACancelledTask() {
        let cancelled = task(.cancelled, assignee: "W", endedAgo: 30)
        for state in [SessionState.starting, .working, .waitingPermission, .error] {
            XCTAssertEqual(decide(.delegator, task: cancelled, session: session("W", state, idleFor: 0)),
                           .close(sessionId: "W"), "\(state)")
        }
    }

    func testTheDelegatorsRequestClosesACancelledTasksWorkerStillRunningSubagents() {
        let cancelled = task(.cancelled, assignee: "W", endedAgo: 30)
        XCTAssertEqual(decide(.delegator, task: cancelled, session: session("W", .finished, idleFor: 0), subagents: 2),
                       .close(sessionId: "W"))
    }

    /// The stop notice is itself typed after the task ended, so it must not read as "may still be acting on it".
    func testTheStopNoticeLinkCTypedDoesNotKeepACancelledTasksWorker() {
        let cancelled = task(.cancelled, assignee: "W", endedAgo: 120)
        XCTAssertEqual(decide(.delegator, task: cancelled, session: session("W", .finished, idleFor: 5), typed: 30),
                       .close(sessionId: "W"))
    }

    /// The worker's own request is made mid-turn, so it still waits for the turn to settle.
    func testTheWorkersOwnRequestOnACancelledTaskStillWaitsForItsTurnToEnd() {
        let cancelled = task(.cancelled, assignee: "W", endedAgo: 30)
        XCTAssertEqual(decide(.worker, task: cancelled, session: session("W", .working, idleFor: 0)), .wait)
    }

    /// Only the busy and typed-into holds are lifted for a cancelled task: the other rules stand.
    func testACancelledTasksWorkerIsStillNeverClosedWhenTheUserOwnsOrWatchesIt() {
        let cancelled = task(.cancelled, assignee: "W", endedAgo: 30)
        guard case .refuse = decide(.delegator, task: cancelled, session: session("W", .working, idleFor: 0, worker: false)) else {
            return XCTFail("a session the user opened is never closed")
        }
        guard case .refuse(let reason) = decide(.delegator, task: cancelled, session: session("W", .working, idleFor: 0), onScreen: true) else {
            return XCTFail("the session on screen is never closed")
        }
        XCTAssertTrue(reason.contains("on screen"), reason)
    }

    /// A worker reused for a later task is not closed out from under it.
    func testACancelledTasksWorkerHoldingAnotherOpenTaskIsKept() {
        let cancelled = task(.cancelled, assignee: "W", endedAgo: 30)
        let later = task(.started, assignee: "W")
        guard case .refuse(let reason) = decide(.delegator, task: cancelled, among: [later], session: session("W", .working, idleFor: 0)) else {
            return XCTFail("a worker carrying another open task must be kept")
        }
        XCTAssertTrue(reason.contains("open task"), reason)
    }

    /// Only a cancel is lifted: a task that failed, expired or was reported keeps the busy hold.
    func testAnEndedTaskThatWasNotCancelledStillRefusesABusyWorker() {
        for state in [TaskState.failed, .expired, .done, .reported] {
            guard case .refuse = decide(.delegator, task: task(state, assignee: "W", endedAgo: 30),
                                        session: session("W", .working, idleFor: 0)) else {
                return XCTFail("\(state) must keep the busy hold")
            }
        }
    }

    // MARK: - Pinned tasks

    /// A task pinned to one session can be carried by that session only.
    func testOnlyItsOwnSessionCanCarryAPinnedTask() {
        let pinned = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "p", targetSessionId: "X")
        XCTAssertTrue(session("X", .ready, idleFor: 0).canCarry(pinned))
        XCTAssertFalse(session("W", .ready, idleFor: 0).canCarry(pinned))
    }

    /// A finished worker is kept for a queued task it could take, but never for one pinned to another
    /// session: that task will never be its.
    func testAQueuedTaskPinnedToAnotherSessionDoesNotKeepAFinishedWorker() {
        let pinnedElsewhere = TaskRecord(fromAgent: .claude, toAgent: .codex, prompt: "p", state: .queued,
                                         createdAt: now, targetSessionId: "X")
        let tasks = [task(.done, assignee: "W", endedAgo: 120), pinnedElsewhere]
        XCTAssertEqual(closable([session("W", .finished, idleFor: 2)], tasks: tasks), ["W"])
    }
}
