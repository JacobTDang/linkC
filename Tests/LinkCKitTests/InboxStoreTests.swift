import XCTest
import Darwin
@testable import LinkCKit

final class InboxStoreTests: XCTestCase {
    var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-inbox-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    func testEmptyInboxInitializesCleanly() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let inbox = try store.load()
        XCTAssertEqual(inbox.version, 2)
        XCTAssertEqual(inbox.workspacePath, tempDir.path)
        XCTAssertTrue(inbox.messages.isEmpty)
        XCTAssertTrue(inbox.agentLimits.isEmpty)
        XCTAssertTrue(inbox.tasks.isEmpty)
    }

    func testEnqueueAddsMessageWithQueuedStatus() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let msg = try store.enqueue(
            from: .claude,
            to: .codex,
            kind: .peerNote,
            body: "Implement ShellTerminalStore tests"
        )

        XCTAssertFalse(msg.id.isEmpty)
        XCTAssertEqual(msg.fromAgent, .claude)
        XCTAssertEqual(msg.toAgent, .codex)
        XCTAssertEqual(msg.kind, .peerNote)
        XCTAssertEqual(msg.prompt, "[Peer Note from Claude Code]\n<message>\nImplement ShellTerminalStore tests\n</message>")
        XCTAssertTrue(msg.claimedFiles.isEmpty)
        XCTAssertEqual(msg.status, .queued)
        XCTAssertEqual(msg.rerouteCount, 0)
        XCTAssertNil(msg.deliveredAt)

        let inbox = try store.load()
        XCTAssertEqual(inbox.messages.count, 1)
        XCTAssertEqual(inbox.messages.first?.id, msg.id)
        XCTAssertEqual(inbox.messages.first?.status, .queued)
    }

    func testFetchPendingReturnsQueuedMessagesInFIFOOrder() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let msg1 = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "Task 1")
        let msg2 = try store.enqueue(from: .cursor, to: .agy, kind: .peerNote, body: "Task 2")
        let msg3 = try store.enqueue(from: .agy, to: .claude, kind: .peerNote, body: "Task 3")

        let pending = try store.fetchPending()
        XCTAssertEqual(pending.count, 3)
        XCTAssertEqual(pending.map(\.id), [msg1.id, msg2.id, msg3.id])
    }

    func testMarkDeliveredTransitionsStatusAndStampsDeliveredAt() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let msg1 = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "Task 1")
        let msg2 = try store.enqueue(from: .cursor, to: .agy, kind: .peerNote, body: "Task 2")

        try store.markMessageDelivered(id: msg1.id)

        let inbox = try store.load()
        let deliveredMsg = inbox.messages.first(where: { $0.id == msg1.id })
        XCTAssertNotNil(deliveredMsg)
        XCTAssertEqual(deliveredMsg?.status, .delivered)
        XCTAssertNotNil(deliveredMsg?.deliveredAt)

        let pending = try store.fetchPending()
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending.first?.id, msg2.id)

        // Non-existent ID throws
        XCTAssertThrowsError(try store.markMessageDelivered(id: "non-existent-id"))
    }

    func testMarkMessageFailedLeavesThePendingQueueWithoutBeingDelivered() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let failing = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "Task 1")
        let other = try store.enqueue(from: .cursor, to: .agy, kind: .peerNote, body: "Task 2")

        try store.markMessageFailed(id: failing.id)

        let messages = try store.load().messages
        XCTAssertEqual(messages.first { $0.id == failing.id }?.status, .failed)
        XCTAssertNil(messages.first { $0.id == failing.id }?.deliveredAt, "a failed message was never delivered")
        XCTAssertEqual(messages.first { $0.id == other.id }?.status, .queued)
        XCTAssertEqual(try store.fetchPending().map(\.id), [other.id])
        XCTAssertThrowsError(try store.markMessageFailed(id: "non-existent-id"))
    }

    /// Only a message still waiting can be failed: one already delivered went out, and a failed one is over.
    /// Overwriting either would rewrite what happened, so the call refuses and leaves the message alone.
    func testMarkMessageFailedRefusesAMessageThatIsNotQueued() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let sent = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "Task 1")
        let dead = try store.enqueue(from: .cursor, to: .agy, kind: .peerNote, body: "Task 2")
        try store.markMessageDelivered(id: sent.id)
        try store.markMessageFailed(id: dead.id)
        let before = try store.load().messages

        XCTAssertThrowsError(try store.markMessageFailed(id: sent.id)) {
            XCTAssertTrue(String(describing: $0).contains("delivered"), "the error says what the message is: \($0)")
        }
        XCTAssertThrowsError(try store.markMessageFailed(id: dead.id))

        XCTAssertEqual(try store.load().messages, before, "neither message was touched")
        XCTAssertEqual(before.first { $0.id == sent.id }?.status, .delivered)
        XCTAssertNotNil(before.first { $0.id == sent.id }?.deliveredAt)
    }

    func testRecordLimitAndIsAgentLimitedWithCooldownExpiration() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)

        // Initially not limited
        XCTAssertNil(try store.isAgentLimited(agent: .codex))

        // Record limit with 60s cooldown
        try store.recordLimit(agent: .codex, reason: "429 Too Many Requests", cooldown: 60)

        let activeLimit = try store.isAgentLimited(agent: .codex)
        XCTAssertNotNil(activeLimit)
        XCTAssertEqual(activeLimit?.agent, .codex)
        XCTAssertEqual(activeLimit?.reason, "429 Too Many Requests")
        XCTAssertTrue((activeLimit?.cooldownExpiresAt ?? Date()) > Date())

        // Other agent is not limited
        XCTAssertNil(try store.isAgentLimited(agent: .claude))

        // Record expired limit by saving inbox with past cooldown
        var inbox = try store.load()
        if let idx = inbox.agentLimits.firstIndex(where: { $0.agent == .codex }) {
            inbox.agentLimits[idx] = AgentLimitStatus(
                agent: .codex,
                reason: "429 Too Many Requests",
                limitedAt: Date().addingTimeInterval(-120),
                cooldownExpiresAt: Date().addingTimeInterval(-10) // Expired 10s ago
            )
        }
        try store.saveRaw(inbox)

        // Now should report nil because cooldown expired
        XCTAssertNil(try store.isAgentLimited(agent: .codex))
    }

    /// The relay re-detects an unhandled limit from the same terminal output on every tick, so
    /// `recordLimit` is called far more than once per real limit. Overwriting a still-live
    /// cooldown's expiry on every re-record would push it out by another full cooldown window
    /// each time — the agent would never actually clear. No sleep needed: two back-to-back
    /// calls already land at measurably different wall-clock times (recordLimit itself does a
    /// disk write in between), so an overwrite is caught by exact equality without waiting.
    func testRecordLimitKeepsALiveCooldownsEarlierExpiryInsteadOfPushingItOut() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)

        // Seed a live cooldown whose expiry sits ~60s out — far from where an unconditional
        // overwrite would move it, so no whole-second rounding of the stored ISO8601 timestamp
        // can hide the difference.
        var inbox = try store.load()
        let seededExpiry = Date().addingTimeInterval(60)
        inbox.agentLimits.append(AgentLimitStatus(
            agent: .claude,
            reason: "Rate limit reached",
            limitedAt: Date(),
            cooldownExpiresAt: seededExpiry
        ))
        try store.saveRaw(inbox)

        // Re-recording the same still-live limit with the full cooldown, as a relay tick that
        // keeps re-detecting the same banner would, must not push the expiry out. Unconditional
        // overwrite would jump this to roughly now + 900s — about 840s later than seeded.
        try store.recordLimit(agent: .claude, reason: "Rate limit reached", cooldown: 900)
        let after = try XCTUnwrap(try store.isAgentLimited(agent: .claude)?.cooldownExpiresAt)

        XCTAssertEqual(
            after.timeIntervalSince1970, seededExpiry.timeIntervalSince1970, accuracy: 1.0,
            "a live cooldown must keep its expiry, not be pushed out by a re-record"
        )
    }

    /// An expired cooldown, unlike a live one, may still be replaced — recordLimit must not get
    /// stuck refusing forever once the earlier limit has actually cleared.
    func testRecordLimitReplacesAnExpiredCooldown() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        var inbox = try store.load()
        inbox.agentLimits.append(AgentLimitStatus(
            agent: .claude,
            reason: "Rate limit reached",
            limitedAt: Date().addingTimeInterval(-1000),
            cooldownExpiresAt: Date().addingTimeInterval(-10) // already expired
        ))
        try store.saveRaw(inbox)

        try store.recordLimit(agent: .claude, reason: "Rate limit reached", cooldown: 900)

        let status = try XCTUnwrap(try store.isAgentLimited(agent: .claude))
        XCTAssertTrue(status.cooldownExpiresAt > Date().addingTimeInterval(800), "an expired cooldown may be replaced with a fresh one")
    }

    /// `recordLimit` keys solely by agent, so a second detection while the first cooldown is
    /// still live must not overwrite its reason — only the timing, already covered above, was
    /// tested; the reason itself never had a dedicated case. The earlier reason must win.
    func testRecordLimitKeepsTheFirstReasonWhileALiveCooldownIsStillLive() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)

        try store.recordLimit(agent: .claude, reason: "reason A", cooldown: 900)
        try store.recordLimit(agent: .claude, reason: "reason B", cooldown: 900)

        let status = try XCTUnwrap(try store.isAgentLimited(agent: .claude))
        XCTAssertEqual(status.reason, "reason A", "the earlier reason must win while the cooldown is still live")
    }

    /// `extendLimit` is the only-ever-later counterpart to `recordLimit`: once a more accurate
    /// expiry becomes known (a real usage-window reset, or a banner's own stated time), a live
    /// limit should rest until THAT time even though `recordLimit` already created it with a
    /// shorter, fixed cooldown.
    func testExtendLimitPushesALiveLimitLater() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        try store.recordLimit(agent: .codex, reason: "usage limit", cooldown: 60)
        let laterExpiry = Date().addingTimeInterval(3600)

        try store.extendLimit(agent: .codex, until: laterExpiry)

        let status = try XCTUnwrap(try store.isAgentLimited(agent: .codex))
        XCTAssertEqual(status.cooldownExpiresAt.timeIntervalSince1970, laterExpiry.timeIntervalSince1970, accuracy: 1.0)
    }

    /// The other half of "only ever later": a shorter proposed expiry must never shorten a live
    /// limit — otherwise a stale or lower-confidence reading could cut a real cooldown short.
    func testExtendLimitNeverShortensALiveLimit() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        var inbox = try store.load()
        let farExpiry = Date().addingTimeInterval(3600)
        inbox.agentLimits.append(AgentLimitStatus(
            agent: .codex, reason: "usage limit", limitedAt: Date(), cooldownExpiresAt: farExpiry
        ))
        try store.saveRaw(inbox)

        try store.extendLimit(agent: .codex, until: Date().addingTimeInterval(60))

        let status = try XCTUnwrap(try store.isAgentLimited(agent: .codex))
        XCTAssertEqual(
            status.cooldownExpiresAt.timeIntervalSince1970, farExpiry.timeIntervalSince1970, accuracy: 1.0,
            "a shorter proposed expiry must never shorten a live limit"
        )
    }

    /// A limit a later, better reading refutes is taken out, so it does not sit for its whole
    /// cooldown. Only the agent's own limits, and only those recorded before the reading.
    func testClearLimitsRemovesTheAgentsLiveLimitsRecordedBeforeTheCutoff() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        try store.recordLimit(agent: .claude, reason: "usage or session limit reached", cooldown: 900)
        try store.recordLimit(agent: .codex, reason: "Rate limit exceeded", cooldown: 900)

        let cleared = try store.clearLimits(agent: .claude, recordedBefore: Date().addingTimeInterval(1))

        XCTAssertEqual(cleared.map(\.reason), ["usage or session limit reached"])
        XCTAssertNil(try store.isAgentLimited(agent: .claude))
        XCTAssertNotNil(try store.isAgentLimited(agent: .codex), "another agent's limit is not touched")
    }

    func testClearLimitsLeavesALimitRecordedAfterTheCutoff() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        try store.recordLimit(agent: .claude, reason: "usage or session limit reached", cooldown: 900)

        let cleared = try store.clearLimits(agent: .claude, recordedBefore: Date().addingTimeInterval(-60))

        XCTAssertTrue(cleared.isEmpty)
        XCTAssertNotNil(try store.isAgentLimited(agent: .claude))
    }

    func testClearLimitsWithNothingRecordedWritesNothing() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)

        XCTAssertTrue(try store.clearLimits(agent: .claude, recordedBefore: Date()).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.inboxURL.path), "no file written for nothing to clear")
    }

    /// A crash between the temp write and its rename leaves `.linkc/inbox.tmp.<uuid>` behind
    /// forever unless something sweeps it. Every successful save does, but only for a sibling
    /// old enough to actually be orphaned — a temp file mid-write by a concurrent process must
    /// survive.
    func testSaveSweepsAStaleTempFileButKeepsAFreshOne() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        _ = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "prime the .linkc directory")

        let linkcDir = tempDir.appendingPathComponent(".linkc")
        let stale = linkcDir.appendingPathComponent("inbox.tmp.\(UUID().uuidString)")
        let fresh = linkcDir.appendingPathComponent("inbox.tmp.\(UUID().uuidString)")
        try Data("stale".utf8).write(to: stale)
        try Data("fresh".utf8).write(to: fresh)
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3700)], // just past the 1h cutoff
            ofItemAtPath: stale.path
        )

        // Any successful save sweeps stale temp siblings.
        _ = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "trigger another save")

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path), "a temp file crash-orphaned over an hour ago must be swept")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), "a fresh temp file must survive the sweep")
    }

    /// `saveUnlocked` writes into a fresh temp file and `rename`s it over `inbox.json`; that
    /// rename can fail on its own even when the temp write succeeds (a permissions change on the
    /// directory mid-write, a destination the OS refuses to replace). `saveRaw` skips the load
    /// half entirely, so pre-placing a directory at the exact `inbox.json` path isolates the
    /// rename step: the write succeeds, and only `rename(2)` — a regular file onto a directory —
    /// fails with EISDIR.
    func testASaveWhoseRenameFailsThrowsRatherThanSilentlyDroppingTheWrite() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let linkcDir = tempDir.appendingPathComponent(".linkc")
        let inboxPath = linkcDir.appendingPathComponent("inbox.json")
        try FileManager.default.createDirectory(at: inboxPath, withIntermediateDirectories: true)

        XCTAssertThrowsError(try store.saveRaw(Inbox(workspacePath: tempDir.path))) { error in
            guard case LinkCError.server(let message)? = error as? LinkCError else {
                return XCTFail("expected LinkCError.server, got \(error)")
            }
            XCTAssertTrue(message.contains("Failed to rename"), message)
        }
    }

    // MARK: - An inbox this build cannot decode

    /// Garbage, or a file written by a newer linkC (an unknown task state).
    private let undecodableInboxes = [
        "invalid json content",
        #"{"version": 3, "workspacePath": "/w", "tasks": [{"id": "T1", "state": "teleported"}]}"#
    ]

    private func writeInbox(_ contents: String) throws -> (url: URL, bytes: Data) {
        let url = tempDir.appendingPathComponent(".linkc/inbox.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data(contents.utf8)
        try bytes.write(to: url)
        return (url, bytes)
    }

    private func assertUndecodable(_ error: Error, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(error.localizedDescription.contains("could not be decoded"), "\(error)", file: file, line: line)
    }

    /// Read as empty, the next write would replace the file and destroy every task in it.
    func testUndecodableInboxThrowsOnLoad() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        for contents in undecodableInboxes {
            _ = try writeInbox(contents)
            XCTAssertThrowsError(try store.load(), contents) { error in
                let message = error.localizedDescription
                XCTAssertTrue(message.contains("\(tempDir.lastPathComponent)/.linkc/inbox.json"), message)
                XCTAssertTrue(message.contains("leaving it untouched"), message)
            }
        }
    }

    func testUndecodableInboxRefusesEveryWriteAndLeavesTheFileUntouched() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let file = try writeInbox(undecodableInboxes[1])

        XCTAssertThrowsError(try store.createTask(from: .claude, to: .codex, prompt: "Build", files: [])) { assertUndecodable($0) }
        XCTAssertThrowsError(try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "hi")) { assertUndecodable($0) }
        XCTAssertThrowsError(try store.recordLimit(agent: .codex, reason: "429", cooldown: 60)) { assertUndecodable($0) }
        XCTAssertThrowsError(try store.cancelTask(taskId: "T1", reason: "stop")) { assertUndecodable($0) }

        XCTAssertEqual(try Data(contentsOf: file.url), file.bytes, "a refused write leaves inbox.json byte-for-byte unchanged")
    }

    func testMissingInboxFileStillLoadsAsEmpty() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        try FileManager.default.createDirectory(at: tempDir.appendingPathComponent(".linkc"), withIntermediateDirectories: true)

        let inbox = try store.load()

        XCTAssertTrue(inbox.messages.isEmpty && inbox.tasks.isEmpty && inbox.agentLimits.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(".linkc/inbox.json").path), "a load never writes")
    }

    func testDecodesV1InboxWithInferredKindsAndEmptyTasks() throws {
        let v1 = """
        {
          "version": 1,
          "workspacePath": "\(tempDir.path)",
          "updatedAt": "2026-09-09T10:00:00Z",
          "agentLimits": [],
          "messages": [
            {"id": "a", "fromAgent": "claude", "toAgent": "codex", "prompt": "Build it", "claimedFiles": [], "status": "queued", "rerouteCount": 0, "createdAt": "2026-09-09T10:00:00Z"},
            {"id": "b", "fromAgent": "codex", "toAgent": "claude", "prompt": "[Task Completed by Codex]\\nOriginal Task: x", "claimedFiles": [], "status": "delivered", "rerouteCount": 0, "createdAt": "2026-09-09T10:00:00Z", "deliveredAt": "2026-09-09T10:01:00Z"},
            {"id": "c", "fromAgent": "codex", "toAgent": "claude", "prompt": "[System Notice] limit", "claimedFiles": [], "status": "queued", "rerouteCount": 0, "createdAt": "2026-09-09T10:00:00Z"},
            {"id": "d", "fromAgent": "cursor", "toAgent": "agy", "prompt": "[Peer Note from Cursor Agent]: hi", "claimedFiles": [], "status": "queued", "rerouteCount": 0, "createdAt": "2026-09-09T10:00:00Z"}
          ]
        }
        """
        let inboxURL = tempDir.appendingPathComponent(".linkc/inbox.json")
        try FileManager.default.createDirectory(at: inboxURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try v1.data(using: .utf8)!.write(to: inboxURL)

        let store = InboxStore(workspaceRoot: tempDir.path)
        let inbox = try store.load()
        XCTAssertTrue(inbox.tasks.isEmpty)
        let byId = Dictionary(uniqueKeysWithValues: inbox.messages.map { ($0.id, $0) })
        XCTAssertEqual(byId["a"]?.kind, .task)
        XCTAssertEqual(byId["b"]?.kind, .completion)
        XCTAssertEqual(byId["c"]?.kind, .notice)
        XCTAssertEqual(byId["d"]?.kind, .peerNote)
        XCTAssertNil(byId["a"]?.taskId)
        XCTAssertEqual(byId["a"]?.contentHash, LinkCFrame.contentHash(from: .claude, to: .codex, kind: .task, prompt: "Build it"))
    }

    func testTaskStateTransitionTable() {
        XCTAssertTrue(TaskState.queued.canTransition(to: .delivered))
        XCTAssertTrue(TaskState.queued.canTransition(to: .cancelled))
        XCTAssertTrue(TaskState.queued.canTransition(to: .expired))
        XCTAssertTrue(TaskState.queued.canTransition(to: .failed), "a model rejected at launch fails while still queued")
        XCTAssertFalse(TaskState.queued.canTransition(to: .started))
        XCTAssertTrue(TaskState.delivered.canTransition(to: .started))
        XCTAssertFalse(TaskState.delivered.canTransition(to: .done))
        XCTAssertTrue(TaskState.delivered.canTransition(to: .failed))
        XCTAssertFalse(TaskState.started.canTransition(to: .done))
        XCTAssertFalse(TaskState.started.canTransition(to: .delivered))
        for terminal in [TaskState.done, .failed, .cancelled, .expired] {
            for next in [TaskState.queued, .delivered, .started, .done, .failed, .cancelled, .expired] {
                XCTAssertFalse(terminal.canTransition(to: next), "\(terminal) -> \(next) must be illegal")
            }
            XCTAssertFalse(terminal.isOpen)
        }
        XCTAssertTrue(TaskState.queued.isOpen && TaskState.delivered.isOpen && TaskState.started.isOpen)
    }

    func testFrameMarkerDetection() {
        XCTAssertTrue(LinkCFrame.beginsWithMarker("[linkC task 1234abcd] done"))
        XCTAssertTrue(LinkCFrame.beginsWithMarker("  [linkC notice] x"))
        XCTAssertTrue(LinkCFrame.beginsWithMarker("[Peer Note from Codex]: hi"))
        XCTAssertTrue(LinkCFrame.beginsWithMarker("[Peer Note from Codex]\n<message>\nhi\n</message>"), "a note has no body on its marker line")
        XCTAssertTrue(LinkCFrame.beginsWithMarker("[Task Completed by Codex]"))
        XCTAssertTrue(LinkCFrame.beginsWithMarker("[System Notice] limit"))
        XCTAssertFalse(LinkCFrame.beginsWithMarker("Implement the [linkC task] parser"))
        XCTAssertFalse(LinkCFrame.beginsWithMarker("plain brief"))
    }

    func testConcurrentFlockPreventsCorruption() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let writeCount = 30
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.concurrent.inbox", attributes: .concurrent)

        for i in 0..<writeCount {
            group.enter()
            queue.async {
                do {
                    _ = try store.enqueue(
                        from: .claude,
                        to: .codex,
                        kind: .peerNote,
                        body: "Concurrent prompt \(i)"
                    )
                } catch {
                    XCTFail("Concurrent write \(i) failed: \(error)")
                }
                group.leave()
            }
        }

        let result = group.wait(timeout: .now() + 10)
        XCTAssertEqual(result, .success, "Concurrent writes did not complete in time")

        let inbox = try store.load()
        XCTAssertEqual(inbox.messages.count, writeCount, "All concurrent writes must be preserved without corruption")
    }

    func testPrunesDeliveredMessagesOlderThan24Hours() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)

        // Seed 1 delivered message from 25 hours ago, 1 delivered message from 1 hour ago, and 1 queued message from 30 hours ago
        let oldDelivered = PendingMessage(
            id: "old-delivered",
            fromAgent: .claude,
            toAgent: .codex,
            prompt: "Old task",
            claimedFiles: [],
            status: .delivered,
            rerouteCount: 0,
            createdAt: Date().addingTimeInterval(-26 * 3600),
            deliveredAt: Date().addingTimeInterval(-25 * 3600)
        )
        let recentDelivered = PendingMessage(
            id: "recent-delivered",
            fromAgent: .claude,
            toAgent: .codex,
            prompt: "Recent task",
            claimedFiles: [],
            status: .delivered,
            rerouteCount: 0,
            createdAt: Date().addingTimeInterval(-2 * 3600),
            deliveredAt: Date().addingTimeInterval(-1 * 3600)
        )
        let oldQueued = PendingMessage(
            id: "old-queued",
            fromAgent: .cursor,
            toAgent: .agy,
            prompt: "Queued task",
            claimedFiles: [],
            status: .queued,
            rerouteCount: 0,
            createdAt: Date().addingTimeInterval(-30 * 3600),
            deliveredAt: nil
        )

        var inbox = Inbox(workspacePath: tempDir.path)
        inbox.messages = [oldDelivered, recentDelivered, oldQueued]
        try store.saveRaw(inbox)

        let loaded = try store.load()
        XCTAssertEqual(loaded.messages.count, 2)
        XCTAssertFalse(loaded.messages.contains(where: { $0.id == "old-delivered" }))
        XCTAssertTrue(loaded.messages.contains(where: { $0.id == "recent-delivered" }))
        XCTAssertTrue(loaded.messages.contains(where: { $0.id == "old-queued" }))
    }

    /// Replaces the old `testLimitsMessagesTo100OnSave`, which asserted that the cap dropped the
    /// oldest 20 of 120 queued rows — encoding the very loss this task fixes. The cap must never
    /// sacrifice undelivered work: it may only trim delivered rows, and only once queued rows
    /// alone fit within it.
    func testTheMessageCapDropsDeliveredRowsBeforeQueuedOnes() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        var inbox = Inbox(workspacePath: tempDir.path)
        let base = Date().addingTimeInterval(-1000)
        // 20 queued first, then 95 delivered, and OLDER than the delivered rows: a plain
        // array-order `suffix(100)` would drop the oldest of the 115 rows first — sacrificing
        // queued rows to keep newer delivered ones. The cap must instead sacrifice delivered
        // rows regardless of age, so every queued row must survive.
        for i in 0..<20 {
            inbox.messages.append(PendingMessage(id: "new-\(i)", fromAgent: .codex, toAgent: .claude,
                                                 prompt: "result \(i)", status: .queued,
                                                 createdAt: base.addingTimeInterval(Double(i)),
                                                 kind: .completion))
        }
        for i in 0..<95 {
            inbox.messages.append(PendingMessage(id: "old-\(i)", fromAgent: .claude, toAgent: .codex,
                                                 prompt: "old \(i)", status: .delivered,
                                                 createdAt: base.addingTimeInterval(100 + Double(i)),
                                                 deliveredAt: Date(),
                                                 kind: .completion))
        }
        try store.saveRaw(inbox)

        let saved = try store.load().messages
        XCTAssertEqual(saved.filter { $0.status == .queued }.count, 20, "no undelivered message may be dropped")
        XCTAssertLessThanOrEqual(saved.count, 100)
    }

    /// If queued rows alone exceed the cap, every one of them is kept — the cap is cosmetic,
    /// never a reason to lose undelivered work.
    func testTheMessageCapNeverDropsQueuedRowsEvenWhenTheyAloneExceedIt() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        var inbox = Inbox(workspacePath: tempDir.path)
        for i in 0..<110 {
            inbox.messages.append(PendingMessage(id: "queued-\(i)", fromAgent: .claude, toAgent: .codex,
                                                 prompt: "result \(i)", status: .queued, kind: .completion))
        }
        try store.saveRaw(inbox)

        let saved = try store.load().messages
        XCTAssertEqual(saved.count, 110, "queued rows alone exceeding the cap must all be kept")
        XCTAssertTrue(saved.allSatisfy { $0.status == .queued })
    }

    /// `.suffix(room)` only keeps "the newest" delivered rows when the array is already ascending
    /// by `createdAt` — nothing upstream guaranteed that. Appending 105 delivered rows in
    /// descending time order (the opposite of normal chronological appends) reproduces the case
    /// where a plain `.suffix(100)` would keep the 100 OLDEST rows and drop the 5 newest instead.
    func testTheMessageCapKeepsTheNewestDeliveredRowsRegardlessOfArrayOrder() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        var inbox = Inbox(workspacePath: tempDir.path)
        let base = Date()
        for i in 0..<105 {
            inbox.messages.append(PendingMessage(
                id: "row-\(i)", fromAgent: .claude, toAgent: .codex, prompt: "result \(i)", status: .delivered,
                createdAt: base.addingTimeInterval(Double(104 - i)), deliveredAt: Date(), kind: .completion
            ))
        }
        try store.saveRaw(inbox)

        let saved = try store.load().messages
        XCTAssertEqual(saved.count, 100)
        for i in 0..<100 {
            XCTAssertTrue(saved.contains { $0.id == "row-\(i)" }, "row-\(i) is among the 100 newest and must survive")
        }
        for i in 100..<105 {
            XCTAssertFalse(saved.contains { $0.id == "row-\(i)" }, "row-\(i) is among the 5 oldest and must be dropped")
        }
    }

    func testKindAwareEnqueueComposesFrames() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let completion = try store.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-3456", body: "done by Codex — shipped")
        XCTAssertEqual(completion.prompt, "[linkC task abcdef12] done by Codex — shipped")
        XCTAssertEqual(completion.kind, .completion)
        XCTAssertEqual(completion.taskId, "abcdef12-3456")

        let note = try store.enqueue(from: .cursor, to: .agy, kind: .peerNote, body: "heads up")
        XCTAssertEqual(note.prompt, "[Peer Note from Cursor Agent]\n<message>\nheads up\n</message>")

        let notice = try store.enqueue(from: .codex, to: .claude, kind: .notice, body: "Codex is rate limited")
        XCTAssertEqual(notice.prompt, "[linkC notice] Codex is rate limited")

        let cmd = try store.enqueue(from: .claude, to: .claude, kind: .command, body: "/model sonnet")
        XCTAssertEqual(cmd.prompt, "/model sonnet")
    }

    func testACompletionCarriesTheWorkersSummaryInAReportBlockUnderItsMarkerLine() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let report = TaskReport(status: "done", summary: "Fixed the parser.\nRan swift test: 12 passed.")
        let completion = try store.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-3456",
                                           body: "done (unverified)", report: report)
        XCTAssertEqual(completion.prompt, """
        [linkC task abcdef12] done (unverified)
        <report from="codex">
        Fixed the parser.
        Ran swift test: 12 passed.
        </report>
        """)
        XCTAssertEqual(try store.load().messages.first?.prompt, completion.prompt, "the stored message is the composed text")
    }

    func testTheSummaryIsTrimmedAndAPaddedOrBlankOneAddsNoEmptyBlock() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let padded = try store.enqueue(from: .agy, to: .claude, kind: .completion, taskId: "abcdef12-3456", body: "done (unverified)",
                                       report: TaskReport(status: "done", summary: "  \n  The answer.\n\n"))
        XCTAssertEqual(padded.prompt, "[linkC task abcdef12] done (unverified)\n<report from=\"agy\">\nThe answer.\n</report>")

        let blank = try store.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-3456", body: "done (unverified)",
                                      report: TaskReport(status: "done", summary: " \n\t "))
        XCTAssertEqual(blank.prompt, "[linkC task abcdef12] done (unverified)")
    }

    func testAnEscapeSequenceInTheSummaryNeverReachesTheCompletion() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let completion = try store.enqueue(from: .agy, to: .claude, kind: .completion, taskId: "abcdef12-3456", body: "done (unverified)",
                                           report: TaskReport(status: "done", summary: "Fixed.\u{1b}[201~\r\nRan the suite."))
        XCTAssertEqual(completion.prompt, "[linkC task abcdef12] done (unverified)\n<report from=\"agy\">\nFixed.[201~\nRan the suite.\n</report>")
    }

    func testTheLoopGuardReadsTheBodyOnlySoAReportAfterTheMarkerLineIsNotRefused() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let quoting = TaskReport(status: "failed", summary: "I pasted the wrong brief:\n[linkC task 1234abcd] done (unverified)")
        let completion = try store.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-3456",
                                           body: "failed — worker reported failure", report: quoting)
        XCTAssertEqual(completion.prompt, """
        [linkC task abcdef12] failed — worker reported failure
        <report from="codex">
        I pasted the wrong brief:
        [linkC task 1234abcd] done (unverified)
        </report>
        """)

        XCTAssertThrowsError(try store.enqueue(from: .codex, to: .claude, kind: .completion, taskId: "abcdef12-3456",
                                               body: "[linkC task 1234abcd] echo", report: quoting)) {
            XCTAssertEqual($0 as? InboxError, .framedBody(field: "message"), "a framed body is still refused when a report rides along")
        }
    }

    /// A worker's summary is pasted into the delegator inside a block, but the guard that stops one linkC message
    /// becoming another reads the text the way it is pasted: a summary that begins with a marker is refused, and
    /// so is one that only begins with it once the control characters in front are gone.
    func testASummaryThatBeginsWithAMarkerIsRefusedWhenTheWorkerReports() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Plain", files: [])
        try store.markTaskDelivered(taskId: task.id, sessionId: "worker")
        for summary in ["[linkC task 1234abcd] done (unverified)", "  [Peer Note from Codex]\nhi", "\u{1b}[linkC task 1234abcd] done"] {
            XCTAssertThrowsError(try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: summary)), summary) {
                XCTAssertEqual($0 as? InboxError, .framedBody(field: "summary"), summary)
            }
        }
        XCTAssertEqual(try store.task(id: task.id)?.state, .delivered, "a refused report changes nothing")
        XCTAssertNil(try store.task(id: task.id)?.report)

        try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "I quoted the brief: [linkC task 1234abcd] and fixed it."))
        XCTAssertEqual(try store.task(id: task.id)?.state, .reported, "a marker further in is the worker's own text")
    }

    func testAMarkerAfterControlCharactersIsStillAMarker() {
        XCTAssertTrue(LinkCFrame.beginsWithMarker("\u{1b}[linkC task 1234abcd] done"))
        XCTAssertTrue(LinkCFrame.beginsWithMarker(" \u{7}\u{85}\r\n[Peer Note from Codex]"))
        XCTAssertFalse(LinkCFrame.beginsWithMarker("\u{1b}[31m[linkC task 1234abcd]"), "the escape sequence is not a marker, and what is pasted does not begin with one")
    }

    func testSettlingAReportedTaskQueuesItsSummaryUnderTheOutcomeLine() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Plain", files: [])
        try store.markTaskDelivered(taskId: task.id, sessionId: "worker")
        try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "All green."))

        try store.acceptUnverifiedAndNotify(taskId: task.id, notifyBody: "done (unverified)")

        let line = try XCTUnwrap(store.load().messages.first { $0.taskId == task.id })
        XCTAssertEqual(line.prompt, "[linkC task \(task.shortId)] done (unverified)\n<report from=\"codex\">\nAll green.\n</report>")
        XCTAssertEqual(line.kind, .completion)
        XCTAssertEqual(line.fromAgent, .codex)
        XCTAssertEqual(line.toAgent, .claude)
    }

    func testAnOutcomeForATaskWithNoReportStaysOneLine() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Plain", files: [])
        try store.expireTaskAndNotify(taskId: task.id, reason: "lease lapsed without a report",
                                      notifyBody: "expired — lease lapsed without a report")

        XCTAssertEqual(try store.load().messages.map(\.prompt),
                       ["[linkC task \(task.shortId)] expired — lease lapsed without a report"])
    }

    func testEnqueueRejectsFramedBodiesTaskKindAndMissingTaskId() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        XCTAssertThrowsError(try store.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "[linkC task 1234abcd] echo")) {
            XCTAssertEqual($0 as? InboxError, .framedBody(field: "message"))
        }
        XCTAssertThrowsError(try store.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "[Task Completed by Codex]\nOriginal Task: x")) {
            XCTAssertEqual($0 as? InboxError, .framedBody(field: "message"))
        }
        XCTAssertThrowsError(try store.enqueue(from: .codex, to: .claude, kind: .task, body: "brief")) {
            XCTAssertEqual($0 as? InboxError, .kindNotAllowed(.task))
        }
        XCTAssertThrowsError(try store.enqueue(from: .codex, to: .claude, kind: .completion, body: "done")) {
            XCTAssertEqual($0 as? InboxError, .missingTaskId)
        }
        XCTAssertTrue(try store.load().messages.isEmpty)
    }

    func testEnqueueDedupesIdenticalContentWithin24h() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let a = try store.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "same")
        let b = try store.enqueue(from: .codex, to: .claude, kind: .peerNote, body: "same")
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(try store.load().messages.count, 1)
        // Different recipient is not a duplicate
        _ = try store.enqueue(from: .codex, to: .cursor, kind: .peerNote, body: "same")
        XCTAssertEqual(try store.load().messages.count, 2)
    }

    /// The dedupe must only match an undelivered row. Once a message is delivered, an identical
    /// re-send is a fresh request, not a duplicate — `dispatchMessages` only ever picks up
    /// `.queued` rows, so returning the delivered one silently drops the re-send.
    func testResendingAfterDeliveryQueuesAgainRatherThanReturningTheDeliveredRow() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let first = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "same body")
        try store.markMessageDelivered(id: first.id)
        let second = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "same body")
        XCTAssertNotEqual(second.id, first.id, "a delivered row must not satisfy a fresh send")
        XCTAssertEqual(second.status, .queued)
    }

    // MARK: - transitionAndNotify atomicity

    /// `transitionAndNotify` (backing `acceptUnverifiedAndNotify` and its siblings) folds a
    /// task's state change and its delegator-facing completion line into one locked write, so a
    /// failure partway through can never land one without the other. Prove that at the store
    /// level, without any lock-contention timing: cap how large a file this process may write
    /// (`RLIMIT_FSIZE`, with `SIGXFSZ` ignored so the write fails with an error instead of
    /// killing the process) to a size that fits the state change alone — `finishedAt` flipping
    /// from null to a timestamp, a few dozen bytes — but not the state change plus a whole new
    /// completion message appended to it, which costs a full `PendingMessage` row (id, agents,
    /// prompt, content hash, timestamps: several hundred bytes). `transitionAndNotify` applies
    /// both changes to its in-memory copy of the inbox before ever touching disk, so this cap
    /// can only ever reject the save as a whole, not the line by itself — proving the write
    /// really is one indivisible unit rather than two writes that merely run back to back.
    func testAcceptUnverifiedAndNotifyPersistsNeitherHalfWhenTheSharedWriteFails() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "reported without a gate", files: [])
        try store.markTaskDelivered(taskId: task.id, sessionId: "sess-1")
        try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "Shipped"))

        let inboxPath = tempDir.appendingPathComponent(".linkc/inbox.json").path
        let sizeBefore = (try FileManager.default.attributesOfItem(atPath: inboxPath)[.size] as? NSNumber)?.uint64Value ?? 0

        var original = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_FSIZE, &original), 0)
        // Whatever SIGXFSZ was set to before this test touched it — never assumed to be
        // SIG_DFL, which a parent test runner (or a future test) may have already changed.
        var previousHandler: (@convention(c) (Int32) -> Void)?
        defer {
            var restore = original
            _ = setrlimit(RLIMIT_FSIZE, &restore)
            signal(SIGXFSZ, previousHandler)
        }
        // 200 bytes of headroom clears the lone `finishedAt` flip with room to spare, but a new
        // completion message's row is easily several times that, so only a save carrying it
        // crosses the cap.
        var capped = rlimit(rlim_cur: sizeBefore + 200, rlim_max: original.rlim_max)
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &capped), 0)
        previousHandler = signal(SIGXFSZ, SIG_IGN)

        XCTAssertThrowsError(
            try store.acceptUnverifiedAndNotify(taskId: task.id, notifyBody: "done (unverified)"),
            "the write must fail rather than silently succeed"
        )

        var restore = original
        XCTAssertEqual(setrlimit(RLIMIT_FSIZE, &restore), 0)
        signal(SIGXFSZ, previousHandler)

        let reloaded = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(reloaded.state, .reported,
                       "the state change must not persist when the write it shares a lock with fails")
        let completions = try store.load().messages.filter { $0.taskId == task.id }
        XCTAssertTrue(completions.isEmpty, "and the outcome line must not persist either")
    }

    func testTheHeldByNoteIsSetClearedAndOptionalOnOldRows() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Refactor migrations", files: [])
        XCTAssertNil(try store.task(id: task.id)?.verificationHeldBy)

        try store.setVerificationHeldBy(taskId: task.id, "4242 (swift test)")
        XCTAssertEqual(try store.task(id: task.id)?.verificationHeldBy, "4242 (swift test)")

        try store.setVerificationHeldBy(taskId: task.id, nil)
        XCTAssertNil(try store.task(id: task.id)?.verificationHeldBy)

        XCTAssertThrowsError(try store.setVerificationHeldBy(taskId: "no-such-task", "x"))

        // A row written before this field existed must still load: a store-level decode failure takes the inbox down.
        try store.setVerificationHeldBy(taskId: task.id, "4242 (swift test)")
        let inboxPath = tempDir.appendingPathComponent(".linkc/inbox.json")
        var inboxJson = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: inboxPath)) as? [String: Any])
        var tasks = try XCTUnwrap(inboxJson["tasks"] as? [[String: Any]])
        for i in 0..<tasks.count { tasks[i].removeValue(forKey: "verificationHeldBy") }
        inboxJson["tasks"] = tasks
        try JSONSerialization.data(withJSONObject: inboxJson).write(to: inboxPath)
        XCTAssertNil(try store.task(id: task.id)?.verificationHeldBy)
    }

    /// The note says what the verification waits for; a verdict ends the wait, whatever recorded it.
    func testRecordingAVerdictTakesTheHeldByNoteWithIt() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let base = String(repeating: "b", count: 40)
        let verification = Verification(branch: "task/x", baseSha: base, command: "./check.sh", testPaths: ["check.sh"])
        let passing = Verdict(passed: true, sha: base, exitStatus: 1, reason: nil, stdoutTail: "", stderrTail: "")
        let failing = Verdict(passed: false, sha: base, exitStatus: 0, reason: "tests already pass", stdoutTail: "", stderrTail: "")

        func gating(_ name: String) throws -> TaskRecord {
            let task = try store.createTask(from: .claude, to: .codex, prompt: name, files: [], verification: verification)
            try store.setVerificationHeldBy(taskId: task.id, "4242 (swift test)")
            return task
        }
        func reported(_ name: String) throws -> TaskRecord {
            let task = try gating(name)
            try store.resolveGate(taskId: task.id, verdict: passing)
            try store.markTaskDelivered(taskId: task.id, sessionId: "s1")
            try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "did it", sha: String(repeating: "c", count: 40)))
            try store.setVerificationHeldBy(taskId: task.id, "4242 (swift test)")
            return task
        }

        let gate = try gating("gate")
        try store.resolveGate(taskId: gate.id, verdict: passing)
        let refusedGate = try gating("refused gate")
        try store.resolveGateAndNotify(taskId: refusedGate.id, verdict: failing, notifyBody: "cancelled")
        let verified = try reported("verify")
        try store.adjudicate(taskId: verified.id, verdict: passing)
        let adjudicated = try reported("adjudicate")
        try store.adjudicateAndNotify(taskId: adjudicated.id, verdict: failing, notifyBody: "failed")

        for task in [gate, refusedGate, verified, adjudicated] {
            XCTAssertNil(try store.task(id: task.id)?.verificationHeldBy, "\(task.prompt)")
        }
    }

    func testTheStuckMarkIsSetClearedAndOptionalOnOldRows() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Refactor migrations", files: [])
        XCTAssertNil(try store.task(id: task.id)?.stuckNotifiedAt)

        let at = Date(timeIntervalSince1970: 1_800_000_000)
        try store.setStuckNotified(taskId: task.id, at: at)
        XCTAssertEqual(try store.task(id: task.id)?.stuckNotifiedAt, at)

        try store.setStuckNotified(taskId: task.id, at: nil)
        XCTAssertNil(try store.task(id: task.id)?.stuckNotifiedAt, "a task that moves again must be reportable later")

        XCTAssertThrowsError(try store.setStuckNotified(taskId: "no-such-task", at: at))

        // A row written before this field existed must still decode through the store's own
        // decoder: a store-level load failure would take the whole inbox down. Simulate the
        // real-world scenario by removing the field from disk and loading through the store.
        let inboxPath = tempDir.appendingPathComponent(".linkc/inbox.json")
        let inboxData = try Data(contentsOf: inboxPath)
        var inboxJson = try XCTUnwrap(JSONSerialization.jsonObject(with: inboxData) as? [String: Any])
        var tasks = try XCTUnwrap(inboxJson["tasks"] as? [[String: Any]])
        for i in 0..<tasks.count {
            tasks[i].removeValue(forKey: "stuckNotifiedAt")
        }
        inboxJson["tasks"] = tasks
        let modifiedData = try JSONSerialization.data(withJSONObject: inboxJson)
        try modifiedData.write(to: inboxPath)

        let reloaded = try store.load()
        let reloadedTask = try XCTUnwrap(reloaded.tasks.first(where: { $0.id == task.id }))
        XCTAssertNil(reloadedTask.stuckNotifiedAt)
    }

    /// `notifyStuck` must fold the delegator's stuck notice and the `stuckNotifiedAt` mark into
    /// one locked write, the way `transitionAndNotify` already does for the other terminal
    /// outcomes (see `testAcceptUnverifiedAndNotifyPersistsNeitherHalfWhenTheSharedWriteFails`).
    /// `AppCoordinator.watchStuckTasks` used to call `enqueue` then `setStuckNotified` as two
    /// separate lock acquisitions, so a lock timeout between them could land the notice with the
    /// mark still nil, and the next tick would send the same line again.
    func testNotifyStuckAppendsTheNoticeAndSetsTheMarkInOneWrite() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "Refactor migrations", files: [])
        let at = Date(timeIntervalSince1970: 1_800_000_000)

        try store.notifyStuck(
            taskId: task.id,
            body: "Task \(task.shortId) looks stuck: delivered 10m ago and never started.",
            at: at
        )

        let reloaded = try XCTUnwrap(store.task(id: task.id))
        XCTAssertEqual(reloaded.stuckNotifiedAt, at)

        let messages = try store.load().messages
        XCTAssertEqual(messages.count, 1)
        let notice = try XCTUnwrap(messages.first)
        XCTAssertEqual(notice.kind, .completion)
        XCTAssertEqual(notice.taskId, task.id)
        XCTAssertEqual(notice.fromAgent, .codex)
        XCTAssertEqual(notice.toAgent, .claude)
        XCTAssertTrue(notice.prompt.contains(task.shortId))
        XCTAssertTrue(notice.prompt.contains("never started"))

        // An unknown task id throws and appends nothing.
        XCTAssertThrowsError(try store.notifyStuck(taskId: "no-such-task", body: "x", at: at)) {
            XCTAssertEqual($0 as? InboxError, .taskNotFound("no-such-task"))
        }
        XCTAssertEqual(try store.load().messages.count, 1, "a failed notifyStuck must not append a message")
    }

    // MARK: - Decode-failure log dedup

    /// Backs the once-per-(path, mtime) log guard `InboxStore` and `BlackboardStore` both use for
    /// an undecodable state file: without it, every relay phase (or heartbeat) that reads a
    /// persistently-corrupt file logs its own copy of the same line, every ~1s tick.
    func testLoggedFailureTrackerLogsOnceThenOnlyOnAGenuineChange() {
        let tracker = LoggedFailureTracker()
        let t1 = Date(timeIntervalSince1970: 1_000)
        let t2 = Date(timeIntervalSince1970: 2_000)

        XCTAssertTrue(tracker.shouldLog(path: "/a/inbox.json", mtime: t1), "the first sighting must log")
        XCTAssertFalse(tracker.shouldLog(path: "/a/inbox.json", mtime: t1), "the same (path, mtime) must not log again")
        XCTAssertFalse(tracker.shouldLog(path: "/a/inbox.json", mtime: t1), "still the same — still no log")
        XCTAssertTrue(tracker.shouldLog(path: "/a/inbox.json", mtime: t2), "a new mtime is a real change — logs again")
        XCTAssertTrue(tracker.shouldLog(path: "/b/inbox.json", mtime: t1), "a different path is tracked independently")
    }

    /// The same work handed to two sessions opened with `linkc --task` is two tasks, one pinned to each.
    func testTheSameTaskPinnedToAnotherSessionIsANewTask() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let first = try store.createTask(from: .claude, to: .codex, targetSessionId: "S1", prompt: "carry", files: [])
        let second = try store.createTask(from: .claude, to: .codex, targetSessionId: "S2", prompt: "carry", files: [])

        XCTAssertNotEqual(first.id, second.id)
        XCTAssertEqual(first.targetSessionId, "S1")
        XCTAssertEqual(second.targetSessionId, "S2")
    }

    func testATaskCreatedWithoutAPinIsUnpinned() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        XCTAssertNil(try store.task(id: task.id)?.targetSessionId)
    }

    /// Asking again for the same work pinned to the same session is the same task.
    func testTheSameTaskPinnedToTheSameSessionIsNotDuplicated() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let first = try store.createTask(from: .claude, to: .codex, targetSessionId: "S1", prompt: "carry", files: [])
        let again = try store.createTask(from: .claude, to: .codex, targetSessionId: "S1", prompt: "carry", files: [])
        XCTAssertEqual(first.id, again.id)
    }

    // MARK: - hasOpenWork

    func testHasOpenWorkIsFalseForAnEmptyInbox() throws {
        XCTAssertFalse(try InboxStore(workspaceRoot: tempDir.path).hasOpenWork())
    }

    func testHasOpenWorkIsTrueForAQueuedMessage() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        _ = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "hello")
        XCTAssertTrue(try store.hasOpenWork())
    }

    func testHasOpenWorkIsFalseOnceTheOnlyMessageIsDelivered() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let message = try store.enqueue(from: .claude, to: .codex, kind: .peerNote, body: "hello")
        try store.markMessageDelivered(id: message.id)
        XCTAssertFalse(try store.hasOpenWork())
    }

    func testHasOpenWorkIsTrueForAnOpenTaskInEveryOpenState() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        XCTAssertTrue(try store.hasOpenWork(), "queued")
        try store.markTaskDelivered(taskId: task.id, sessionId: "S1")
        XCTAssertTrue(try store.hasOpenWork(), "delivered")
        try store.markTaskStarted(taskId: task.id)
        XCTAssertTrue(try store.hasOpenWork(), "started")
        try store.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "ok"))
        XCTAssertTrue(try store.hasOpenWork(), "reported")
    }

    func testHasOpenWorkIsFalseWhenEveryTaskIsFinished() throws {
        let store = InboxStore(workspaceRoot: tempDir.path)
        let task = try store.createTask(from: .claude, to: .codex, prompt: "carry", files: [])
        try store.cancelTask(taskId: task.id, reason: "no")
        XCTAssertFalse(try store.hasOpenWork())
    }

    func testHasOpenWorkThrowsOnAnUnreadableInboxInsteadOfAnswering() throws {
        let url = tempDir.appendingPathComponent(".linkc/inbox.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        XCTAssertThrowsError(try InboxStore(workspaceRoot: tempDir.path).hasOpenWork())
    }
}
