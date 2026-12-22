import XCTest
@testable import LinkCKit

/// `linkc_send_message` and `linkc_switch_model` with a `task_id` reach the worker that holds that
/// task, not the first session of its agent (spec 2026-11-11 §5).
final class MCPServerTaskRoutingTests: XCTestCase {
    private var tempDir: URL!
    private var inbox: InboxStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mcp-routing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        inbox = InboxStore(workspaceRoot: tempDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private func server(modelSwitcher: MCPServer.ModelSwitcher? = nil) -> MCPServer {
        MCPServer(workspaceRoot: tempDir.path, inboxStore: inbox, modelSwitcher: modelSwitcher,
                  environment: ["LINKC_AGENT": "claude"], ancestorResolver: { _ in nil },
                  modelSettings: { .seeded }, sessionResolver: { nil }, usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none)
    }

    private func call(_ server: MCPServer, _ tool: String, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": arguments]]
        let response = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let text = ((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
        return (text, result["isError"] as? Bool ?? false)
    }

    private func codexTask(heldBy worker: String?) throws -> TaskRecord {
        let task = try inbox.createTask(from: .claude, to: .codex, prompt: "part \(UUID().uuidString)", files: [])
        if let worker { try inbox.markTaskDelivered(taskId: task.id, sessionId: worker) }
        return task
    }

    // MARK: - linkc_send_message

    func testAMessageWithATaskIdIsAddressedToThatTasksWorker() throws {
        _ = try codexTask(heldBy: "W1")
        let task = try codexTask(heldBy: "W2")

        let result = try call(server(), "linkc_send_message", ["to": "codex", "message": "also cover the edge case", "task_id": task.shortId])

        XCTAssertFalse(result.isError, result.text)
        let message = try XCTUnwrap(inbox.fetchPending().first)
        XCTAssertEqual(message.toSessionId, "W2")
        XCTAssertEqual(message.toAgent, .codex)
        XCTAssertNil(message.taskId, "taskId routes a notice to the delegator; a message to a worker must not set it")
    }

    func testAMessageWithoutATaskIdIsAddressedToNoSessionInParticular() throws {
        _ = try codexTask(heldBy: "W1")
        let result = try call(server(), "linkc_send_message", ["to": "codex", "message": "hello"])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertNil(try XCTUnwrap(inbox.fetchPending().first).toSessionId)
    }

    func testAMessageForAnUnknownTaskIsRefused() throws {
        let result = try call(server(), "linkc_send_message", ["to": "codex", "message": "hi", "task_id": "deadbeef"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testAMessageForATaskNoWorkerHoldsYetIsRefusedWithTheReason() throws {
        let task = try codexTask(heldBy: nil)
        let result = try call(server(), "linkc_send_message", ["to": "codex", "message": "hi", "task_id": task.id])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("no worker"), result.text)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testAMessageForATaskOfAnotherAgentIsRefused() throws {
        let task = try codexTask(heldBy: "W1")
        let result = try call(server(), "linkc_send_message", ["to": "cursor", "message": "hi", "task_id": task.id])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("Codex"), result.text)
        XCTAssertTrue(result.text.contains("Cursor"), result.text)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testAMessageWithATaskIdNeedsNoTo() throws {
        _ = try codexTask(heldBy: "W1")
        let task = try codexTask(heldBy: "W2")

        let result = try call(server(), "linkc_send_message", ["message": "also cover the edge case", "task_id": task.shortId])

        XCTAssertFalse(result.isError, result.text)
        let message = try XCTUnwrap(inbox.fetchPending().first)
        XCTAssertEqual(message.toSessionId, "W2")
        XCTAssertEqual(message.toAgent, .codex)
    }

    func testAMessageWithATaskIdAndNoToRefusesATaskNoWorkerHoldsYetWithTheReason() throws {
        let task = try codexTask(heldBy: nil)
        let result = try call(server(), "linkc_send_message", ["message": "hi", "task_id": task.id])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("no worker"), result.text)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testAMessageWithAnUnknownTaskIdAndNoToSaysTheTaskIsUnknown() throws {
        let result = try call(server(), "linkc_send_message", ["message": "hi", "task_id": "deadbeef"])
        XCTAssertTrue(result.isError)
        XCTAssertFalse(result.text.contains("'to'"), result.text)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testAMessageWithNeitherToNorATaskIdStillNamesTheMissingTo() throws {
        let result = try call(server(), "linkc_send_message", ["message": "hi"])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("'to'"), result.text)
    }

    func testAMessageWhoseToNamesAnotherAgentThanTheTasksIsRefusedWithBothNames() throws {
        let task = try codexTask(heldBy: "W1")
        let result = try call(server(), "linkc_send_message", ["to": "agy", "message": "hi", "task_id": task.id])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.contains("Codex") && result.text.contains("Antigravity"), result.text)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    // MARK: - A `to` taken from the task is not taken from one that is over

    private func settled(_ state: TaskState) throws -> TaskRecord {
        let task = try codexTask(heldBy: "W1")
        switch state {
        case .cancelled: try inbox.cancelTask(taskId: task.id, reason: "no longer needed")
        case .failed: try inbox.failTask(taskId: task.id, reason: "the session ended")
        case .expired: try inbox.expireTask(taskId: task.id, reason: "no report in time")
        case .done:
            try inbox.reportTask(taskId: task.id, report: TaskReport(status: "done", summary: "finished"))
            try inbox.acceptUnverified(taskId: task.id)
        default: XCTFail("\(state) is not a state a task ends in")
        }
        return task
    }

    func testAMessageWithATaskIdAndNoToRefusesATaskThatIsOverNamingItsState() throws {
        for state in [TaskState.done, .failed, .cancelled, .expired] {
            let task = try settled(state)

            let result = try call(server(), "linkc_send_message", ["message": "one more thing", "task_id": task.id])

            XCTAssertTrue(result.isError, "\(state): \(result.text)")
            XCTAssertTrue(result.text.contains(state.rawValue), "names the state: \(result.text)")
            XCTAssertTrue(result.text.contains(task.shortId), result.text)
            XCTAssertFalse(result.text.contains("queued"), result.text)
        }
        XCTAssertTrue(try inbox.fetchPending().isEmpty, "nothing was queued for a worker that is no longer on the task")
    }

    func testAMessageForARerouteTaskNamesItsCopy() throws {
        let original = try codexTask(heldBy: "W1")
        try inbox.cancelTask(taskId: original.id, reason: "rerouted to Cursor after limit")
        let copy = try inbox.createTask(from: .claude, to: .cursor, prompt: original.prompt, files: [], hop: 1, force: true)
        try inbox.markRerouted(taskId: original.id, to: copy.id)

        let result = try call(server(), "linkc_send_message", ["message": "one more thing", "task_id": original.id])

        XCTAssertTrue(result.isError, result.text)
        XCTAssertTrue(result.text.contains("rerouted"), result.text)
        XCTAssertTrue(result.text.contains(copy.id), "names the copy by its id: \(result.text)")
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testAMessageThatNamesTheTaskIsOverInTheMessageStaysAsItWas() throws {
        // `to` given is the caller's own statement of where the message goes: only an inferred one is refused.
        let task = try settled(.cancelled)

        let result = try call(server(), "linkc_send_message", ["to": "codex", "message": "one more thing", "task_id": task.id])

        XCTAssertFalse(result.isError, result.text)
    }

    func testAnOpenTaskIsNotAffected() throws {
        for state in [TaskState.delivered, .started] {
            let task = try codexTask(heldBy: "W9")
            if state == .started { try inbox.markTaskStarted(taskId: task.id) }

            let result = try call(server(), "linkc_send_message", ["message": "hello", "task_id": task.id])

            XCTAssertFalse(result.isError, "\(state): \(result.text)")
        }
    }

    func testANonStringToWithATaskIdIsAnErrorNotIgnored() throws {
        let task = try codexTask(heldBy: "W1")

        for bad in [7, true, ["codex"], ["agent": "codex"]] as [Any] {
            let result = try call(server(), "linkc_send_message", ["to": bad, "message": "hi", "task_id": task.id])

            XCTAssertTrue(result.isError, "\(bad): \(result.text)")
            XCTAssertTrue(result.text.contains("to must be a string"), result.text)
        }
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testANullOrEmptyToWithATaskIdIsAbsentAsBefore() throws {
        let task = try codexTask(heldBy: "W1")

        for absent in [NSNull(), ""] as [Any] {
            let result = try call(server(), "linkc_send_message", ["to": absent, "message": "hi", "task_id": task.id])

            XCTAssertFalse(result.isError, "\(absent): \(result.text)")
        }
    }

    func testSendMessageToolDescriptionSaysToIsOptionalWithTaskId() throws {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/list"]
        let response = try XCTUnwrap(server().handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        let send = try XCTUnwrap(tools.first { $0["name"] as? String == "linkc_send_message" })
        let props = try XCTUnwrap((send["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        let toDesc = try XCTUnwrap((props["to"] as? [String: Any])?["description"] as? String)
        XCTAssertTrue(toDesc.contains("task_id"), toDesc)
    }

    func testTwoIdenticalMessagesForDifferentWorkersAreBothQueued() throws {
        let first = try codexTask(heldBy: "W1")
        let second = try codexTask(heldBy: "W2")
        _ = try call(server(), "linkc_send_message", ["to": "codex", "message": "rebase on main", "task_id": first.id])
        _ = try call(server(), "linkc_send_message", ["to": "codex", "message": "rebase on main", "task_id": second.id])
        XCTAssertEqual(Set(try inbox.fetchPending().compactMap(\.toSessionId)), ["W1", "W2"])
    }

    func testAMessageWrittenBeforeToSessionIdExistedStillDecodes() throws {
        let json = #"{"id":"M1","fromAgent":"claude","toAgent":"codex","prompt":"hi","status":"queued","createdAt":0}"#
        let message = try JSONDecoder().decode(PendingMessage.self, from: Data(json.utf8))
        XCTAssertNil(message.toSessionId)
    }

    // MARK: - linkc_switch_model

    func testAModelSwitchWithATaskIdIsAddressedToThatTasksWorkerAndTakesItsAgent() throws {
        let model = try XCTUnwrap(AgentModelSettings.seeded.model(for: .codex, tier: .light))
        let task = try codexTask(heldBy: "W2")

        let result = try call(server(), "linkc_switch_model", ["model": model, "task_id": task.id])

        XCTAssertFalse(result.isError, result.text)
        let command = try XCTUnwrap(inbox.fetchPending().first)
        XCTAssertEqual(command.kind, .command)
        XCTAssertEqual(command.toAgent, .codex)
        XCTAssertEqual(command.toSessionId, "W2")
    }

    func testTheInAppSwitcherIsGivenTheTasksWorker() throws {
        final class Seen: @unchecked Sendable { var sessionId: String?? }
        let seen = Seen()
        let model = try XCTUnwrap(AgentModelSettings.seeded.model(for: .codex, tier: .light))
        let task = try codexTask(heldBy: "W2")
        let switching = server(modelSwitcher: { _, _, sessionId, _ in
            seen.sessionId = sessionId
            return "switched"
        })

        let result = try call(switching, "linkc_switch_model", ["model": model, "task_id": task.id])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(seen.sessionId, .some("W2"))
    }

    func testAModelSwitchForATaskNoWorkerHoldsYetIsRefused() throws {
        let model = try XCTUnwrap(AgentModelSettings.seeded.model(for: .codex, tier: .light))
        let task = try codexTask(heldBy: nil)
        let result = try call(server(), "linkc_switch_model", ["model": model, "task_id": task.id])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }

    func testAModelSwitchNamingAnotherAgentThanItsTasksIsRefused() throws {
        let model = try XCTUnwrap(AgentModelSettings.seeded.model(for: .codex, tier: .light))
        let task = try codexTask(heldBy: "W1")
        let result = try call(server(), "linkc_switch_model", ["agent": "claude", "model": model, "task_id": task.id])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(try inbox.fetchPending().isEmpty)
    }
}
