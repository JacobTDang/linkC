import XCTest
@testable import LinkCKit

/// The user's messages out of a transcript, and finding and reaching one on Claude Code's full screen.
final class PromptRailTests: XCTestCase {
    // MARK: - The messages

    private func timeline(_ lines: [String]) -> PromptTimeline {
        var timeline = PromptTimeline()
        for line in lines { if let line = TranscriptLine.decode(line) { timeline.add(line) } }
        return timeline
    }

    private func user(_ id: String, _ content: String, _ more: String = "") -> String {
        #"{"type":"user","uuid":"\#(id)","message":{"role":"user","content":\#(content)}\#(more)}"#
    }

    private func reply(_ text: String, sidechain: Bool = false) -> String {
        #"{"type":"assistant","isSidechain":\#(sidechain),"message":{"content":[{"type":"text","text":"\#(text)"}]}}"#
    }

    func testAMessageAndTheLastWordsOfItsAnswer() {
        let marks = timeline([
            user("a", #""add a cart""#, #","origin":{"kind":"human"}"#), reply("Looking."), reply("The cart is in."),
            user("b", #"[{"type":"image"},{"type":"text","text":"[Image #1] like this"}]"#), reply("inner", sidechain: true),
        ]).marks
        XCTAssertEqual(marks, [PromptMark(id: "a", text: "add a cart", reply: "The cart is in."),
                               PromptMark(id: "b", text: "[Image #1] like this", reply: nil)])
    }

    func testAMessageSentWhileClaudeWorkedCounts() {
        let line = #"{"type":"attachment","uuid":"q","attachment":{"type":"queued_command","commandMode":"prompt","prompt":"and the footer","origin":{"kind":"human"}}}"#
        XCTAssertEqual(timeline([line]).marks.map(\.text), ["and the footer"])
        XCTAssertTrue(timeline([line.replacingOccurrences(of: #""prompt","prompt""#, with: #""task-notification","prompt""#)]).marks.isEmpty)
        XCTAssertTrue(timeline([line.replacingOccurrences(of: "human", with: "peer")]).marks.isEmpty)
    }

    func testWhatTheUserDidNotWriteIsLeftOut() {
        XCTAssertTrue(timeline([
            user("1", #""x""#, #","isMeta":true"#), user("2", #""x""#, #","isCompactSummary":true"#),
            user("3", #""x""#, #","isSidechain":true"#), user("4", #""x""#, #","origin":{"kind":"task-notification"}"#),
            user("5", #""<command-name>/compact</command-name>""#), user("6", #""<local-command-stdout>ok</local-command-stdout>""#),
            user("7", #"[{"type":"tool_result","tool_use_id":"t","content":"x"}]"#), user("8", #""  ""#),
            user("9", #""<bash-input>ls</bash-input>""#), user("10", #""[Request interrupted by user]""#),
        ]).marks.isEmpty)
    }

    func testAPastedMessageCounts() {
        let marks = timeline([user("a", #""<pasted_content id=\"1f\">\nerror: no such file\n</pasted_content id=\"1f\">""#)]).marks
        XCTAssertEqual(marks.map(\.text), ["error: no such file"])
    }

    func testAMessageReadTwiceIsOneMark() {
        XCTAssertEqual(timeline([user("a", #""one""#), user("b", #""two""#), user("a", #""one""#)]).marks.map(\.id), ["a", "b"])
    }

    func testTheEarlierPartGoesInFront() {
        var late = timeline([reply("done with one"), user("b", #""two""#)])
        late.prepend(timeline([user("a", #""one""#)]))
        XCTAssertEqual(late.marks, [PromptMark(id: "a", text: "one", reply: "done with one"), PromptMark(id: "b", text: "two", reply: nil)])
    }

    /// The tracker reads a long transcript's end first and the rest after it, off the main thread.
    @MainActor
    func testTheTrackerHasTheMessagesOfALongTranscriptInOrder() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let long = String(repeating: "x", count: 40_000)
        var lines: [String] = []
        for index in 0..<60 {
            lines += [user("u\(index)", #""message \#(index)""#), reply("answer \(index)"),
                      #"{"type":"user","uuid":"r\#(index)","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"\#(long)"}]}}"#]
        }
        let first = folder.appendingPathComponent("first.jsonl"), second = folder.appendingPathComponent("second.jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: first)
        try Data((user("z", #""afresh""#) + "\n").utf8).write(to: second)
        let tracker = UsageTracker(log: { XCTFail($0) })
        tracker.bind(sessionId: "S", transcriptPath: first.path)
        tracker.refreshSession("S")
        XCTAssertEqual(tracker.sessionPrompts("S").last?.text, "message 59", "the end is there at once")
        XCTAssertLessThan(tracker.sessionPrompts("S").count, 60)
        for read in tracker.earlierReads["S"] ?? [] { await read.value }
        XCTAssertEqual(tracker.sessionPrompts("S").map(\.text), (0..<60).map { "message \($0)" })
        XCTAssertEqual(tracker.sessionPrompts("S").map(\.reply), (0..<60).map { "answer \($0)" })
        tracker.bind(sessionId: "S", transcriptPath: second.path)
        tracker.refreshSession("S")
        XCTAssertEqual(tracker.sessionPrompts("S").map(\.text), ["afresh"], "after /clear it is another conversation")
    }

    // MARK: - The screen

    private func marks(_ texts: [String]) -> [PromptMark] {
        texts.enumerated().map { PromptMark(id: "\($0.offset)", text: $0.element, reply: nil) }
    }

    func testTheScreensPromptsEndAtTheInputBox() {
        let screen = PromptScreen(rows: ["❯ add a cart", "", "⏺ Done", "❯ and a footer", "────────", "❯ not sent yet", "────────"])
        XCTAssertEqual(screen.prompts, [.init(row: 0, text: "add a cart"), .init(row: 3, text: "and a footer")])
    }

    func testAMessageThatStartsWithAPasteIsReadFromTheRowUnderItsTag() {
        XCTAssertEqual(PromptScreen(rows: ["❯ <pasted_content id=\"02af\">", "  error: no such file", "  at line 3"]).prompts,
                       [.init(row: 0, text: "error: no such file")])
    }

    /// Claude Code's side pane, a file tree say, stands on the same rows as the conversation.
    func testTheConversationEndsAtASidePane() {
        func width(_ rows: [String]) -> Int {
            let cells = rows.map(Array.init)
            return PromptScreen.conversationWidth(rows: rows.count, columns: 40) { cells[$0].indices.contains($1) ? cells[$0][$1] : " " }
        }
        let left = ["❯ where is it?", "⏺ | a table |", "", "  text", "────────", "❯ "]
        XCTAssertEqual(width(left), 40)
        let split = left.enumerated().map { $0 < 4 ? $1.padding(toLength: 28, withPad: " ", startingAt: 0) + "│ README" : $1 }
        XCTAssertEqual(width(split), 28)
        XCTAssertEqual(width(split.enumerated().map { $0 == 2 ? "" : $1 }), 40, "a line that stops is a table's")
    }

    @MainActor func testTheTerminalsScrollBarGoesWhileTheProgramScrollsItself() throws {
        let view = LinkCTerminalView(frame: CGRect(x: 0, y: 0, width: 600, height: 400))
        let bar = try XCTUnwrap(view.scrollBar)
        view.dataReceived(slice: Array("\u{1b}[?1049h".utf8)[...])
        XCTAssertEqual(bar.alphaValue, 0)
        view.dataReceived(slice: Array("\u{1b}[?1049l".utf8)[...])
        XCTAssertEqual(bar.alphaValue, 1)
    }

    func testAPromptIsKnownByItsFirstRowOrItsCutHeader() {
        let marks = marks(["add **a** cart\nwith   two rows", "yes", "yes, and make it blue", "a long message that goes on and on past the edge"])
        func found(_ text: String) -> [Int] { PromptScreen.candidates(for: text, in: marks, columns: 40) }
        XCTAssertEqual(found("add a cart"), [0], "its first row")
        XCTAssertEqual(found("add a cart with two rows"), [0], "the header, on one row")
        XCTAssertEqual(found("add a cart wi…"), [0])
        XCTAssertEqual(found("yes"), [1], "not the longer one that starts the same")
        XCTAssertEqual(found("a long message that goes on and on"), [3], "wrapped at the edge")
        XCTAssertEqual(found("/compact"), [])
    }

    func testAPastesTagsAndWideCharactersMatch() {
        let marks = marks(["look at this\n\nerror: no such file", "日本語 🎉 text"])
        XCTAssertEqual(PromptScreen.candidates(for: "look at this <pasted_content id=\"02af\"> error: no su…", in: marks, columns: 80), [0])
        XCTAssertEqual(PromptScreen.candidates(for: "look at this <pasted_conte…", in: marks, columns: 80), [0])
        XCTAssertEqual(PromptScreen.candidates(for: "日\0本\0語\0 🎉\0 text", in: marks, columns: 80), [1])
    }

    func testTheCurrentOneIsTheFirstOnScreen() {
        let marks = marks(["one", "yes", "two", "yes", "three"])
        func current(_ rows: [String], last: Int? = nil) -> Int? { PromptScreen(rows: rows).current(in: marks, columns: 80, last: last) }
        XCTAssertEqual(current(["❯ two", "", "text", "❯ yes"]), 2)
        XCTAssertEqual(current(["❯ yes", "", "❯ three"]), 3, "the next prompt tells the two apart")
        XCTAssertEqual(current(["❯ yes", "text"], last: 0), 1, "else the one nearest the last")
        XCTAssertEqual(current(["❯ yes", "text"], last: 4), 3)
        XCTAssertEqual(current(["❯ /compact", "text", "❯ three"]), 4, "one that is no mark is passed over")
        XCTAssertNil(current(["text"]))
        XCTAssertEqual(current(["text", "❯ two", "", "❯ yes", "", "❯ three"]), 4, "with no header it is at the end: the last one")
        XCTAssertEqual(current(["", "❯ one", "", "❯ yes"]), 0, "or at the start: the first")
    }

    // MARK: - Reaching one

    /// Plays Claude Code's full screen: a wheel that speeds up, and a header row that a click goes to.
    private struct FullScreen {
        var lines: [(prompt: Int?, text: String)] = []
        var top: Int
        /// A click brought a message to the top: no header covers it until the next move.
        var landed = false
        /// Which way the wheel last turned. The first event the other way is lost, as a worn wheel's bounce.
        var direction = 0
        let height = 24
        /// Prompts it has let go of, as after a resume.
        init(_ texts: [String], answers: [Int], from first: Int = 0) {
            for (index, text) in texts.enumerated() where index >= first {
                lines.append((index, "❯ " + text))
                lines.append((nil, ""))
                for row in 0..<answers[index % answers.count] { lines.append((nil, "  answer \(row)")) }
                lines.append((nil, ""))
            }
            top = 0
            top = end
        }
        var end: Int { max(0, lines.count - height) }
        /// The prompt a header names. It is a row late: one just above the view is not named yet.
        private var above: Int? { lines[..<max(0, top - 1)].lastIndex { $0.prompt != nil } }
        var rows: [String] {
            var rows = lines[top..<min(top + height, lines.count)].map(\.text)
            if top < end, !landed, let above { rows[0] = lines[above].text }
            return rows + ["────────", "❯ ", "────────"]
        }
        mutating func apply(_ move: PromptJump.Move) {
            let wasLanded = landed
            landed = false
            switch move {
            case .wheel(var events):
                if direction * events < 0 { events -= events.signum() }
                direction = events == 0 ? -direction : events.signum()
                let speed = min(6, 1 + abs(events) / 12)
                top = max(0, min(end, top + events * speed))
            case .header:
                if top < end, !wasLanded, let above { top = above }
                landed = true
            case .start: top = 0
            case .end: top = end
            }
        }
    }

    private func jump(to target: Int, _ texts: [String], answers: [Int] = [1, 3, 12, 40, 90], from first: Int = 0,
                      startingAt start: PromptJump.Move = .end) -> (end: PromptJump.End?, isOnTop: Bool, moves: Int) {
        var screen = FullScreen(texts, answers: answers, from: first)
        screen.apply(start)
        var jump = PromptJump(target: target, marks: marks(texts), columns: 80)
        for moves in 0..<200 {
            switch jump.next(PromptScreen(rows: screen.rows)) {
            case .move(let move): screen.apply(move)
            case .ended(let end): return (end, screen.lines[screen.top..<screen.top + 3].contains { $0.prompt == target }, moves)
            }
        }
        return (nil, false, 200)
    }

    func testEveryMessageCanBeReachedFromEitherEnd() {
        let texts = (0..<80).map { "message number \($0)" }
        for start in [PromptJump.Move.start, .end] {
            for target in 0..<74 {
                let result = jump(to: target, texts, startingAt: start)
                XCTAssertEqual(result.end, .reached, "\(target)")
                XCTAssertTrue(result.isOnTop, "\(target)")
                XCTAssertLessThan(result.moves, 40, "\(target)")
            }
        }
    }

    func testMessagesThatSayTheSameAreToldApart() {
        let texts = (0..<60).map { [10, 11, 12, 13, 30, 44, 59].contains($0) ? "status?" : "message number \($0)" }
        for target in [10, 11, 12, 13, 30, 44] {
            for start in [PromptJump.Move.start, .end] {
                let result = jump(to: target, texts, startingAt: start)
                XCTAssertEqual(result.end, .reached, "\(target)")
                XCTAssertTrue(result.isOnTop, "\(target)")
                XCTAssertLessThan(result.moves, 45, "\(target)")
            }
        }
    }

    /// Nothing on screen says where it is, so the first move is blind and can go the wrong way.
    func testAJumpFromAmongMessagesThatSayTheSameIsAsQuick() {
        let texts = (0..<150).map { (60...62).contains($0) ? "status?" : "message number \($0)" }
        var screen = FullScreen(texts, answers: [40])
        screen.top = screen.lines.firstIndex { $0.prompt == 61 }! + 10
        var jump = PromptJump(target: 100, marks: marks(texts), columns: 80), moves = 0
        while case .move(let move) = jump.next(PromptScreen(rows: screen.rows)), moves < 200 { screen.apply(move); moves += 1 }
        XCTAssertTrue(screen.lines[screen.top..<screen.top + 3].contains { $0.prompt == 100 })
        XCTAssertLessThan(moves, 25)
    }

    func testTheLastMessagesAreReachedAtTheEndOfTheConversation() {
        let texts = (0..<20).map { "message number \($0)" }
        for target in 15..<20 { XCTAssertEqual(jump(to: target, texts, answers: [2], startingAt: .start).end, .reached, "\(target)") }
    }

    func testAMessageThatIsNoLongerThereIsSaidToBeGone() {
        let texts = (0..<40).map { "message number \($0)" }
        XCTAssertEqual(jump(to: 3, texts, from: 20).end, .gone)
        XCTAssertEqual(jump(to: 25, texts, from: 20).end, .reached)
    }

    // MARK: - The rail

    func testTheRailGroupsMarksThatWouldTouch() {
        let few = PromptRailLayout(count: 10, room: 400)
        XCTAssertEqual(few.height, 108)
        XCTAssertEqual(few.ticks, 10)
        XCTAssertEqual(few.item(at: 25), 2)
        for (count, room) in [(70, 900.0), (500, 200.0)] {
            let many = PromptRailLayout(count: count, room: room)
            XCTAssertLessThanOrEqual(many.height, min(room, 320))
            XCTAssertGreaterThanOrEqual(many.offset(ofTick: 1), PromptRailLayout.spacing, "never a wall of ticks")
            XCTAssertEqual(many.tick(of: 0), 0)
            XCTAssertEqual(many.tick(of: count - 1), many.ticks - 1)
            XCTAssertEqual(many.item(at: -5), 0)
            XCTAssertEqual(many.item(at: 999), count - 1)
        }
    }
}
