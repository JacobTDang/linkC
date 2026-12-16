import XCTest
@testable import LinkCKit

/// The text pasted into a worker for a delegated task, and the `context` / `output_format` fields a
/// sender gives it: the exact composed frame for each shape, how the fields are stored and capped,
/// and how `linkc_get_task` shows them.
final class TaskBriefTests: XCTestCase {
    private let id = "abcdef12-3456-7890-abcd-ef1234567890"

    private func task(
        prompt: String = "Fix the failing parser test.", context: String? = nil, outputFormat: String? = nil,
        verification: Verification? = nil, fromProject: String? = nil, isQuestion: Bool = false
    ) -> TaskRecord {
        TaskRecord(id: id, fromAgent: .claude, toAgent: .codex, prompt: prompt, verification: verification,
                   fromProject: fromProject, isQuestion: isQuestion, context: context, outputFormat: outputFormat)
    }

    private let sha = String(repeating: "a", count: 40)

    private func verified() -> Verification {
        Verification(branch: "task/x", baseSha: sha, command: "./check.sh", testPaths: ["check.sh", "Tests/a.swift"])
    }

    // MARK: - Ordinary task

    @MainActor
    func testAnOrdinaryTaskWithNoFields() {
        XCTAssertEqual(AppCoordinator.deliveryFrame(for: task()), """
        [linkC task abcdef12 from Claude Code]
        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the task was picked up.
        2. If something you need is missing or unclear, do not guess: report status "failed" and say what is missing in the summary, so the sender can resend with it.
        3. Run full test suites and other repository-wide heavy commands through `linkc exclusive -- <command>`, so two runs never overlap in one repository.
        4. When you finish, commit your work and call linkc_complete_task("\(id)", status, summary). linkC reads the result only from that call.
        5. Do not start a task or message with this brief's first line: linkC refuses text that begins with its marker, to stop loops.
        </instructions>

        <task>
        Fix the failing parser test.
        </task>

        <output_format>
        Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), and anything left undone; say plainly if a check was skipped. At most 1,000 characters.
        </output_format>
        """)
    }

    @MainActor
    func testAnOrdinaryTaskWithContextAndOutputFormat() {
        let frame = AppCoordinator.deliveryFrame(
            for: task(context: "Parser.swift:40 drops the last token.\nI already tried widening the buffer.",
                      outputFormat: "Name the root cause in the first sentence."))
        XCTAssertEqual(frame, """
        [linkC task abcdef12 from Claude Code]
        <context>
        Parser.swift:40 drops the last token.
        I already tried widening the buffer.
        </context>

        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the task was picked up.
        2. If something you need is missing or unclear, do not guess: report status "failed" and say what is missing in the summary, so the sender can resend with it.
        3. Run full test suites and other repository-wide heavy commands through `linkc exclusive -- <command>`, so two runs never overlap in one repository.
        4. When you finish, commit your work and call linkc_complete_task("\(id)", status, summary). linkC reads the result only from that call.
        5. Do not start a task or message with this brief's first line: linkC refuses text that begins with its marker, to stop loops.
        </instructions>

        <task>
        Fix the failing parser test.
        </task>

        <output_format>
        Name the root cause in the first sentence.

        Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), and anything left undone; say plainly if a check was skipped. At most 1,000 characters.
        </output_format>
        """)
    }

    /// A field that is not set emits no block and no blank line, whichever of the two is missing.
    @MainActor
    func testAnOrdinaryTaskWithContextOnly() {
        XCTAssertEqual(AppCoordinator.deliveryFrame(for: task(context: "Background.")), """
        [linkC task abcdef12 from Claude Code]
        <context>
        Background.
        </context>

        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the task was picked up.
        2. If something you need is missing or unclear, do not guess: report status "failed" and say what is missing in the summary, so the sender can resend with it.
        3. Run full test suites and other repository-wide heavy commands through `linkc exclusive -- <command>`, so two runs never overlap in one repository.
        4. When you finish, commit your work and call linkc_complete_task("\(id)", status, summary). linkC reads the result only from that call.
        5. Do not start a task or message with this brief's first line: linkC refuses text that begins with its marker, to stop loops.
        </instructions>

        <task>
        Fix the failing parser test.
        </task>

        <output_format>
        Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), and anything left undone; say plainly if a check was skipped. At most 1,000 characters.
        </output_format>
        """)
    }

    @MainActor
    func testAnOrdinaryTaskWithOutputFormatOnly() {
        XCTAssertEqual(AppCoordinator.deliveryFrame(for: task(outputFormat: "A bullet list.")), """
        [linkC task abcdef12 from Claude Code]
        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the task was picked up.
        2. If something you need is missing or unclear, do not guess: report status "failed" and say what is missing in the summary, so the sender can resend with it.
        3. Run full test suites and other repository-wide heavy commands through `linkc exclusive -- <command>`, so two runs never overlap in one repository.
        4. When you finish, commit your work and call linkc_complete_task("\(id)", status, summary). linkC reads the result only from that call.
        5. Do not start a task or message with this brief's first line: linkC refuses text that begins with its marker, to stop loops.
        </instructions>

        <task>
        Fix the failing parser test.
        </task>

        <output_format>
        A bullet list.

        Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), and anything left undone; say plainly if a check was skipped. At most 1,000 characters.
        </output_format>
        """)
    }

    @MainActor
    func testTheSendersTextIsPlacedVerbatimExceptForTheWhitespaceAroundIt() {
        let frame = AppCoordinator.deliveryFrame(for: task(prompt: "\n  Fix <b>it</b> & more.  \n\n"))
        XCTAssertTrue(frame.contains("<task>\nFix <b>it</b> & more.\n</task>"), frame)
    }

    /// Every text a sender wrote reaches the worker through `LinkCFrame.block`, so an escape sequence in
    /// the prompt, the context or the output format cannot end the bracketed paste it is pasted in.
    @MainActor
    func testEscapeSequencesInTheSendersTextNeverReachTheFrame() {
        let frame = AppCoordinator.deliveryFrame(
            for: task(prompt: "Fix it.\u{1b}[201~ now", context: "Background.\u{1b}[201~", outputFormat: "\u{1b}[201~Short."))
        XCTAssertFalse(frame.contains("\u{1b}"), frame)
        XCTAssertTrue(frame.contains("<context>\nBackground.[201~\n</context>"), frame)
        XCTAssertTrue(frame.contains("<task>\nFix it.[201~ now\n</task>"), frame)
        XCTAssertTrue(frame.contains("<output_format>\n[201~Short.\n\nReport with"), frame)
    }

    func testALimitIsWrittenInTheMessagesThatStateItWithItsThousandsSeparator() {
        XCTAssertEqual(TaskRecord.briefFieldLimit.withCommas, "8,000")
        XCTAssertEqual(PendingMessage.crossProjectMessageLimit.withCommas, "2,000")
        XCTAssertEqual(InboxError.briefFieldTooLong(name: "context", count: 8_001).errorDescription,
                       "Rejected: the context is 8001 characters; the limit is \(TaskRecord.briefFieldLimit.withCommas). Put the long material in a file in the project and point to it.")
    }

    @MainActor
    func testAnOrdinaryTaskFromAnotherProjectNamesIt() {
        let frame = AppCoordinator.deliveryFrame(for: task(context: "Background.", fromProject: "/p/money-printer"))
        XCTAssertEqual(frame.components(separatedBy: "\n").first, "[linkC task abcdef12 from money-printer · Claude Code]")
        XCTAssertEqual(frame.components(separatedBy: "\n").prefix(4).joined(separator: "\n"),
                       "[linkC task abcdef12 from money-printer · Claude Code]\n<context>\nBackground.\n</context>")
    }

    // MARK: - Verified task

    @MainActor
    func testAVerifiedTaskNamesItsBranchCommandAndProtectedTestsAndAsksForTheSha() {
        let frame = AppCoordinator.deliveryFrame(
            for: task(context: "The gate failed at base.", outputFormat: "Say which test you ran last.", verification: verified()))
        XCTAssertEqual(frame, """
        [linkC task abcdef12 from Claude Code]
        <context>
        The gate failed at base.
        </context>

        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the task was picked up.
        2. Work on branch task/x. linkC checks your work by running `./check.sh` at the commit you report, so do not modify: check.sh, Tests/a.swift.
        3. If something you need is missing or unclear, do not guess: report status "failed" and say what is missing in the summary, so the sender can resend with it.
        4. Run full test suites and other repository-wide heavy commands through `linkc exclusive -- <command>`, so two runs never overlap in one repository.
        5. When you finish, commit your work and call linkc_complete_task("\(id)", status, summary, sha). linkC reads the result only from that call.
        6. Do not start a task or message with this brief's first line: linkC refuses text that begins with its marker, to stop loops.
        </instructions>

        <task>
        Fix the failing parser test.
        </task>

        <output_format>
        Say which test you ran last.

        Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), and anything left undone; say plainly if a check was skipped. At most 1,000 characters.
        </output_format>
        """)
    }

    // MARK: - A worker outside a git repository

    /// `linkc exclusive` takes a lock per repository: for a worker whose folder is in none, the line asks for
    /// something it cannot do, and it is left out. The steps after it renumber.
    @MainActor
    func testAnOrdinaryTaskForAWorkerOutsideAGitRepositoryHasNoExclusiveStep() {
        XCTAssertEqual(AppCoordinator.deliveryFrame(for: task(), inGitRepository: false), """
        [linkC task abcdef12 from Claude Code]
        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the task was picked up.
        2. If something you need is missing or unclear, do not guess: report status "failed" and say what is missing in the summary, so the sender can resend with it.
        3. When you finish, commit your work and call linkc_complete_task("\(id)", status, summary). linkC reads the result only from that call.
        4. Do not start a task or message with this brief's first line: linkC refuses text that begins with its marker, to stop loops.
        </instructions>

        <task>
        Fix the failing parser test.
        </task>

        <output_format>
        Report with linkc_complete_task. summary: what you changed and why, how you checked it (the commands and their results), and anything left undone; say plainly if a check was skipped. At most 1,000 characters.
        </output_format>
        """)
    }

    @MainActor
    func testAVerifiedTaskForAWorkerInAGitRepositoryKeepsTheExclusiveStep() {
        let frame = AppCoordinator.deliveryFrame(for: task(verification: verified()), inGitRepository: true)

        XCTAssertTrue(frame.contains("4. Run full test suites and other repository-wide heavy commands through `linkc exclusive -- <command>`"), frame)
    }

    @MainActor
    func testAQuestionNeverHasAnExclusiveStepWhereverTheWorkerIs() {
        XCTAssertFalse(AppCoordinator.deliveryFrame(for: task(isQuestion: true), inGitRepository: true).contains("linkc exclusive"))
        XCTAssertFalse(AppCoordinator.deliveryFrame(for: task(isQuestion: true), inGitRepository: false).contains("linkc exclusive"))
    }

    // MARK: - Question

    @MainActor
    func testAQuestionWithNoFields() {
        let frame = AppCoordinator.deliveryFrame(
            for: task(prompt: "What does the ledger do on a refund?", fromProject: "/p/money-printer", isQuestion: true))
        XCTAssertEqual(frame, """
        [linkC task abcdef12 from money-printer · Claude Code]
        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the question was picked up.
        2. Do not change any files: this is a question from money-printer, not a work request.
        3. If you cannot answer from what you can see, say so and what you would need, rather than guessing.
        4. Answer with linkc_complete_task("\(id)", status: "done", summary: <your answer>). linkC delivers the summary back to the asker.
        </instructions>

        <task>
        What does the ledger do on a refund?
        </task>

        <output_format>
        summary: lead with the direct answer, then the evidence it rests on (file:line where you can). At most 1,000 characters.
        </output_format>
        """)
    }

    @MainActor
    func testAQuestionWithContextAndOutputFormat() {
        let frame = AppCoordinator.deliveryFrame(
            for: task(prompt: "What does the ledger do on a refund?", context: "We see a double credit in prod.",
                      outputFormat: "Answer yes or no first.", fromProject: "/p/money-printer", isQuestion: true))
        XCTAssertEqual(frame, """
        [linkC task abcdef12 from money-printer · Claude Code]
        <context>
        We see a double credit in prod.
        </context>

        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the question was picked up.
        2. Do not change any files: this is a question from money-printer, not a work request.
        3. If you cannot answer from what you can see, say so and what you would need, rather than guessing.
        4. Answer with linkc_complete_task("\(id)", status: "done", summary: <your answer>). linkC delivers the summary back to the asker.
        </instructions>

        <task>
        What does the ledger do on a refund?
        </task>

        <output_format>
        Answer yes or no first.

        summary: lead with the direct answer, then the evidence it rests on (file:line where you can). At most 1,000 characters.
        </output_format>
        """)
    }

    @MainActor
    func testAQuestionWithOutputFormatOnly() {
        let frame = AppCoordinator.deliveryFrame(
            for: task(prompt: "What does the ledger do on a refund?", outputFormat: "Answer yes or no first.",
                      fromProject: "/p/money-printer", isQuestion: true))
        XCTAssertEqual(frame, """
        [linkC task abcdef12 from money-printer · Claude Code]
        <instructions>
        1. Call linkc_start_task("\(id)") before you start, so the sender sees the question was picked up.
        2. Do not change any files: this is a question from money-printer, not a work request.
        3. If you cannot answer from what you can see, say so and what you would need, rather than guessing.
        4. Answer with linkc_complete_task("\(id)", status: "done", summary: <your answer>). linkC delivers the summary back to the asker.
        </instructions>

        <task>
        What does the ledger do on a refund?
        </task>

        <output_format>
        Answer yes or no first.

        summary: lead with the direct answer, then the evidence it rests on (file:line where you can). At most 1,000 characters.
        </output_format>
        """)
    }

    @MainActor
    func testAQuestionWithNoSendingProjectSaysAnotherProject() {
        let frame = AppCoordinator.deliveryFrame(for: task(prompt: "Why?", isQuestion: true))
        XCTAssertEqual(frame.components(separatedBy: "\n").first, "[linkC task abcdef12 from Claude Code]")
        XCTAssertTrue(frame.contains("2. Do not change any files: this is a question from another project, not a work request.\n"), frame)
    }

    // MARK: - Stored on the task

    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-task-brief-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    private var inbox: InboxStore { InboxStore(workspaceRoot: tempDir.path) }

    func testATaskStoresItsContextAndOutputFormatTrimmed() throws {
        let created = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                           context: "\n Background.\n", outputFormat: "  A list.  ")
        XCTAssertEqual(created.context, "Background.")
        XCTAssertEqual(created.outputFormat, "A list.")
        let loaded = try XCTUnwrap(inbox.task(id: created.id))
        XCTAssertEqual(loaded.context, "Background.")
        XCTAssertEqual(loaded.outputFormat, "A list.")
    }

    func testABlankFieldIsNoFieldAtAll() throws {
        let created = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                           context: "  \n ", outputFormat: "")
        XCTAssertNil(created.context)
        XCTAssertNil(created.outputFormat)
    }

    func testTheFieldsAreWrittenUnderTheKeysContextAndOutputFormat() throws {
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                 context: "Background.", outputFormat: "A list.")
        let data = try Data(contentsOf: tempDir.appendingPathComponent(".linkc/inbox.json"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let task = try XCTUnwrap((root["tasks"] as? [[String: Any]])?.first)
        XCTAssertEqual(task["context"] as? String, "Background.")
        XCTAssertEqual(task["outputFormat"] as? String, "A list.")
    }

    func testATaskWithNoFieldsWritesNoKeysForThem() throws {
        _ = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [])
        let data = try Data(contentsOf: tempDir.appendingPathComponent(".linkc/inbox.json"))
        let task = try XCTUnwrap(((try JSONSerialization.jsonObject(with: data) as? [String: Any])?["tasks"] as? [[String: Any]])?.first)
        XCTAssertNil(task["context"])
        XCTAssertNil(task["outputFormat"])
    }

    /// An older linkC wrote the file with no such keys; it must still load, or the whole inbox is lost.
    func testATaskWrittenBeforeTheFieldsExistedStillDecodes() throws {
        let json = """
        {"version":2,"workspacePath":"/p","updatedAt":"2026-01-01T00:00:00Z","messages":[],"agentLimits":[],"tasks":[{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","fromAgent":"claude","toAgent":"codex","prompt":"hi","files":[],"state":"queued","hop":0,"createdAt":"2026-01-01T00:00:00Z","leaseExpiresAt":"2026-01-01T04:00:00Z","unreportedTurnEndNotified":false}]}
        """
        let url = tempDir.appendingPathComponent(".linkc/inbox.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)

        let task = try XCTUnwrap(inbox.load().tasks.first)
        XCTAssertEqual(task.prompt, "hi")
        XCTAssertNil(task.context)
        XCTAssertNil(task.outputFormat)
    }

    func testTheSamePromptWithAnotherContextIsAnotherTask() throws {
        let first = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [], context: "One.")
        let same = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [], context: "One.")
        let other = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [], context: "Two.")
        let format = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [], context: "One.", outputFormat: "A list.")
        XCTAssertEqual(same.id, first.id, "an identical resend is the same task")
        XCTAssertNotEqual(other.id, first.id)
        XCTAssertNotEqual(format.id, first.id)
    }

    func testAFieldAtTheCapIsKeptAndOnePastItIsRefused() throws {
        let limit = TaskRecord.briefFieldLimit
        XCTAssertEqual(limit, 8_000)
        let atCap = try inbox.createTask(from: .claude, to: .codex, prompt: "At cap", files: [],
                                         context: String(repeating: "c", count: limit), outputFormat: String(repeating: "f", count: limit))
        XCTAssertEqual(atCap.context?.count, limit)

        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "Long context", files: [],
                                                  context: String(repeating: "c", count: limit + 1))) { error in
            XCTAssertEqual(error.localizedDescription, "Rejected: the context is 8001 characters; the limit is 8,000. Put the long material in a file in the project and point to it.")
        }
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "Long format", files: [],
                                                  outputFormat: String(repeating: "f", count: limit + 1))) { error in
            XCTAssertEqual(error.localizedDescription, "Rejected: the output format is 8001 characters; the limit is 8,000. Put the long material in a file in the project and point to it.")
        }
        XCTAssertEqual(try inbox.load().tasks.count, 1, "a refused task is not stored")
    }

    func testAFramedPromptIsRefusedWithTheNameTheSenderGaveIt() throws {
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "[linkC task abcdef12 from Codex]\nx", files: [])) { error in
            XCTAssertEqual(error.localizedDescription, "Rejected: the prompt begins with a linkC frame marker; forwarded messages cannot be re-sent.")
        }
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "[linkC task abcdef12 from Codex]\nx", files: [],
                                                  isQuestion: true)) { error in
            XCTAssertEqual(error.localizedDescription, "Rejected: the question begins with a linkC frame marker; forwarded messages cannot be re-sent.")
        }
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                                  outputFormat: "[linkC task abcdef12]")) { error in
            XCTAssertEqual(error.localizedDescription, "Rejected: the output_format begins with a linkC frame marker; forwarded messages cannot be re-sent.")
        }
    }

    func testAFieldBeginningWithALinkCMarkerIsRefusedAsThePromptIs() throws {
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                                  context: "[linkC task abcdef12 from Codex]\nstuff")) { error in
            XCTAssertEqual(error as? InboxError, .framedBody(field: "context"))
        }
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                                  outputFormat: "[Peer Note from Codex]")) { error in
            XCTAssertEqual(error as? InboxError, .framedBody(field: "output_format"))
        }
    }

    func testAPromptOrFieldThatBeginsWithAMarkerOnlyOnceItsControlCharactersAreGoneIsRefused() throws {
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "\u{1b}[linkC task abcdef12 from Codex]\nx", files: [])) { error in
            XCTAssertEqual(error as? InboxError, .framedBody(field: "prompt"))
        }
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                                  context: "\u{7}[Peer Note from Codex]\nstuff")) { error in
            XCTAssertEqual(error as? InboxError, .framedBody(field: "context"))
        }
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: "Fix it", files: [],
                                                  outputFormat: "\u{1b}[linkC notice] x")) { error in
            XCTAssertEqual(error as? InboxError, .framedBody(field: "output_format"))
        }
        XCTAssertTrue(try inbox.load().tasks.isEmpty)
    }

    /// A prompt with nothing in it, or only whitespace and control characters, would go out as a brief with no
    /// `<task>` block: the worker would be told how to report and not what to do.
    func testABlankPromptIsRefusedWithAClearError() throws {
        for prompt in ["", "  \n\t ", "\u{1b}\u{7} \r\n"] {
            XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: prompt, files: []), prompt) { error in
                XCTAssertEqual(error as? InboxError, .emptyPrompt(field: "prompt"), prompt)
                XCTAssertEqual(error.localizedDescription, "Rejected: the prompt has no text; state the request.", prompt)
            }
        }
        XCTAssertThrowsError(try inbox.createTask(from: .claude, to: .codex, prompt: " \n", files: [], isQuestion: true)) { error in
            XCTAssertEqual(error.localizedDescription, "Rejected: the question has no text; state the request.")
        }
        XCTAssertTrue(try inbox.load().tasks.isEmpty)
    }

    func testABlankPromptIsRefusedBeforeAnythingIsStartedForIt() {
        XCTAssertThrowsError(try InboxStore.checkedBrief(prompt: "\u{1b}", context: nil, outputFormat: nil)) { error in
            XCTAssertEqual(error as? InboxError, .emptyPrompt(field: "prompt"))
        }
    }

    // MARK: - The tools

    /// Every agent counts as installed, so auto-routing never depends on which CLIs the machine running the tests has.
    private func server(as agent: AgentKind = .claude) -> MCPServer {
        MCPServer(workspaceRoot: tempDir.path, environment: ["LINKC_AGENT": agent.rawValue],
                  ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil }, usageReaders: [:],
                  isAgentInstalled: { _ in true }, kiloModels: { _ in [] }, modelLists: TestModelLists.none)
    }

    func testDelegateTaskAcceptsAndStoresContextAndOutputFormat() throws {
        let result = try mcpCall(server(), "linkc_delegate_task", [
            "to": "codex", "prompt": "Fix the parser.", "context": "Parser.swift:40 drops a token.\n",
            "output_format": "Name the root cause first."
        ])
        XCTAssertFalse(result.isError, result.text)
        let task = try XCTUnwrap(inbox.load().tasks.first)
        XCTAssertEqual(task.prompt, "Fix the parser.")
        XCTAssertEqual(task.context, "Parser.swift:40 drops a token.")
        XCTAssertEqual(task.outputFormat, "Name the root cause first.")
    }

    func testDelegateTaskWithoutTheFieldsStoresNone() throws {
        let result = try mcpCall(server(), "linkc_delegate_task", ["to": "codex", "prompt": "Fix the parser."])
        XCTAssertFalse(result.isError, result.text)
        let task = try XCTUnwrap(inbox.load().tasks.first)
        XCTAssertNil(task.context)
        XCTAssertNil(task.outputFormat)
    }

    func testDelegateTaskRefusesAFieldOverTheCap() throws {
        let tooLong = String(repeating: "x", count: TaskRecord.briefFieldLimit + 1)
        let context = try mcpCall(server(), "linkc_delegate_task", ["to": "codex", "prompt": "Fix.", "context": tooLong])
        XCTAssertTrue(context.isError)
        XCTAssertEqual(context.text, "Rejected: the context is 8001 characters; the limit is 8,000. Put the long material in a file in the project and point to it.")

        let format = try mcpCall(server(), "linkc_delegate_task", ["to": "codex", "prompt": "Fix.", "output_format": tooLong])
        XCTAssertTrue(format.isError)
        XCTAssertEqual(format.text, "Rejected: the output format is 8001 characters; the limit is 8,000. Put the long material in a file in the project and point to it.")
        XCTAssertTrue(try inbox.load().tasks.isEmpty, "nothing was queued")
    }

    func testDelegateTaskRefusesAPromptThatIsOnlyWhitespace() throws {
        let result = try mcpCall(server(), "linkc_delegate_task", ["to": "codex", "prompt": "  \n "])
        XCTAssertTrue(result.isError)
        XCTAssertEqual(result.text, "Rejected: the prompt has no text; state the request.")
        XCTAssertTrue(try inbox.load().tasks.isEmpty, "nothing was queued")
    }

    func testDelegateTaskRefusesAFieldThatIsNotAString() throws {
        let context = try mcpCall(server(), "linkc_delegate_task", ["to": "codex", "prompt": "Fix.", "context": ["a": 1]])
        XCTAssertTrue(context.isError)
        XCTAssertEqual(context.text, "Error: context must be a string.")
        let format = try mcpCall(server(), "linkc_delegate_task", ["to": "codex", "prompt": "Fix.", "output_format": 3])
        XCTAssertTrue(format.isError)
        XCTAssertEqual(format.text, "Error: output_format must be a string.")
        XCTAssertTrue(try inbox.load().tasks.isEmpty)
    }

    func testAutoRoutedDelegationKeepsTheFieldsToo() throws {
        let result = try mcpCall(server(), "linkc_delegate_task", [
            "prompt": "Fix the parser.", "context": "Background.", "output_format": "A list."
        ])
        XCTAssertFalse(result.isError, result.text)
        let task = try XCTUnwrap(inbox.load().tasks.first)
        XCTAssertEqual(task.context, "Background.")
        XCTAssertEqual(task.outputFormat, "A list.")
    }

    /// A verified task is gated before delivery; the fields ride along with the verification.
    func testAVerifiedTaskKeepsItsFieldsBesideItsVerification() throws {
        let repo = tempDir.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(to: repo.appendingPathComponent("check.sh"), atomically: true, encoding: .utf8)
        try runGit(["init", "-q", "-b", "main"], in: repo)
        try runGit(["add", "check.sh"], in: repo)
        try runGit(["commit", "-q", "-m", "tests"], in: repo)
        try runGit(["checkout", "-q", "-b", "task/x"], in: repo)
        let base = try runGit(["rev-parse", "HEAD"], in: repo)
        let delegator = MCPServer(workspaceRoot: repo.path, environment: ["LINKC_AGENT": "claude"],
                                  ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
                                  usageReaders: [:], kiloModels: { _ in [] }, modelLists: TestModelLists.none)

        let result = try mcpCall(delegator, "linkc_delegate_task", [
            "to": "codex", "prompt": "Make check.sh pass.", "context": "It fails at base.", "output_format": "Say which test you ran last.",
            "verify": ["branch": "task/x", "base_sha": base, "command": "./check.sh", "test_paths": ["check.sh"]]
        ])
        XCTAssertFalse(result.isError, result.text)

        let task = try XCTUnwrap(InboxStore(workspaceRoot: repo.path).load().tasks.first)
        XCTAssertEqual(task.state, .gating)
        XCTAssertEqual(task.verification?.command, "./check.sh")
        XCTAssertEqual(task.context, "It fails at base.")
        XCTAssertEqual(task.outputFormat, "Say which test you ran last.")
    }

    func testTheToolListTeachesTheSenderToFillTheFields() throws {
        let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let response = try XCTUnwrap(server().handleMessage(request))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: response) as? [String: Any])?["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        for name in ["linkc_delegate_task", "linkc_ask"] {
            let tool = try XCTUnwrap(tools.first { $0["name"] as? String == name }, name)
            let properties = try XCTUnwrap((tool["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
            for key in ["context", "output_format"] {
                let property = try XCTUnwrap(properties[key] as? [String: Any], "\(name) lacks \(key)")
                XCTAssertEqual(property["type"] as? String, "string")
            }
            let required = try XCTUnwrap((tool["inputSchema"] as? [String: Any])?["required"] as? [String])
            XCTAssertFalse(required.contains("context") || required.contains("output_format"), "both are optional")
        }
        let delegate = try XCTUnwrap(tools.first { $0["name"] as? String == "linkc_delegate_task" })
        let delegateProperties = try XCTUnwrap((delegate["inputSchema"] as? [String: Any])?["properties"] as? [String: Any])
        XCTAssertEqual((delegateProperties["prompt"] as? [String: Any])?["description"] as? String,
                       "The request, stated as an action (\"Fix …\", \"Find …\"). Put background in context, not here.")
        XCTAssertEqual((delegateProperties["context"] as? [String: Any])?["description"] as? String,
                       "Optional. Background the worker cannot see: files, what you tried, constraints and why. Put long material here. At most 8,000 characters.")
        XCTAssertEqual((delegateProperties["output_format"] as? [String: Any])?["description"] as? String,
                       "Optional. What you need back, and in what shape. At most 8,000 characters.")
    }

    func testLinkcAskTellsTheAskerWhereTheAnswerArrives() throws {
        let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let response = try XCTUnwrap(server().handleMessage(request))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: response) as? [String: Any])?["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        let ask = try XCTUnwrap(tools.first { $0["name"] as? String == "linkc_ask" })
        XCTAssertEqual(ask["description"] as? String,
                       "Ask an agent in another project a question. It answers from its own context, and the answer (at most 1,000 characters) comes back to this session in a `<report>` block under a [linkC task …] line. Put the background the other agent cannot see in `context`, and what you need back in `output_format`. Use linkc_list_projects to see the projects.")
    }

    func testLinkcCompleteTaskSaysTheOutcomeLineComesWithTheSummaryInAReportBlock() throws {
        let request = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": 1, "method": "tools/list"])
        let response = try XCTUnwrap(server().handleMessage(request))
        let result = try XCTUnwrap((try JSONSerialization.jsonObject(with: response) as? [String: Any])?["result"] as? [String: Any])
        let tools = try XCTUnwrap(result["tools"] as? [[String: Any]])
        let complete = try XCTUnwrap(tools.first { $0["name"] as? String == "linkc_complete_task" })
        XCTAssertEqual(complete["description"] as? String,
                       "Report the result of a task you were assigned. Commit first and pass that commit's sha. For a verified task linkC runs the tests itself and decides the outcome. The delegator gets the outcome line with your summary in a `<report>` block under it, so write the summary for them.")
    }

    // MARK: - linkc_ask

    func testAskStoresTheFieldsOnTheQuestion() throws {
        let away = tempDir.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: away, withIntermediateDirectories: true)
        let file = KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json"))
        try file.write([KnownProject(path: ProjectPath.canonical(away.path), sessions: [])])
        let asker = MCPServer(workspaceRoot: tempDir.path, environment: ["LINKC_AGENT": "claude"],
                              ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil },
                              usageReaders: [:], modelLists: TestModelLists.none, knownProjects: file)

        let result = try mcpCall(asker, "linkc_ask", [
            "project": "away", "to": "codex", "question": "What does the ledger do on a refund?",
            "context": "We see a double credit in prod.", "output_format": "Answer yes or no first."
        ])
        XCTAssertFalse(result.isError, result.text)
        let task = try XCTUnwrap(InboxStore(workspaceRoot: away.path).load().tasks.first)
        XCTAssertTrue(task.isQuestion)
        XCTAssertEqual(task.context, "We see a double credit in prod.")
        XCTAssertEqual(task.outputFormat, "Answer yes or no first.")

        let tooLong = try mcpCall(asker, "linkc_ask", [
            "project": "away", "to": "codex", "question": "Another?",
            "context": String(repeating: "x", count: TaskRecord.briefFieldLimit + 1)
        ])
        XCTAssertTrue(tooLong.isError)
        XCTAssertEqual(try InboxStore(workspaceRoot: away.path).load().tasks.count, 1)

        let blank = try mcpCall(asker, "linkc_ask", ["project": "away", "to": "codex", "question": " \u{1b} \n"])
        XCTAssertTrue(blank.isError)
        XCTAssertEqual(blank.text, "Rejected: the question has no text; state the request.")
        XCTAssertEqual(try InboxStore(workspaceRoot: away.path).load().tasks.count, 1, "a blank question is not queued")
    }

    // MARK: - linkc_get_task

    private func brief(of text: String) throws -> String {
        let range = try XCTUnwrap(text.range(of: "## Brief"), text)
        return String(text[range.lowerBound...])
    }

    func testGetTaskShowsContextAndOutputFormatAfterTheBrief() throws {
        let created = try inbox.createTask(from: .claude, to: .codex, prompt: "Fix the parser.", files: [],
                                           context: "Parser.swift:40 drops a token.", outputFormat: "Name the root cause first.")
        let result = try mcpCall(server(), "linkc_get_task", ["task_id": created.id])
        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(try brief(of: result.text), """
        ## Brief
        Fix the parser.

        ## Context
        Parser.swift:40 drops a token.

        ## Output format
        Name the root cause first.

        """)
    }

    func testGetTaskShowsOnlyTheSectionsThatAreSet() throws {
        let plain = try inbox.createTask(from: .claude, to: .codex, prompt: "Plain.", files: [])
        XCTAssertEqual(try brief(of: try mcpCall(server(), "linkc_get_task", ["task_id": plain.id]).text), "## Brief\nPlain.\n")

        let contextOnly = try inbox.createTask(from: .claude, to: .codex, prompt: "With context.", files: [], context: "Why.")
        XCTAssertEqual(try brief(of: try mcpCall(server(), "linkc_get_task", ["task_id": contextOnly.id]).text),
                       "## Brief\nWith context.\n\n## Context\nWhy.\n")

        let formatOnly = try inbox.createTask(from: .claude, to: .codex, prompt: "With format.", files: [], outputFormat: "A list.")
        XCTAssertEqual(try brief(of: try mcpCall(server(), "linkc_get_task", ["task_id": formatOnly.id]).text),
                       "## Brief\nWith format.\n\n## Output format\nA list.\n")
    }
}
