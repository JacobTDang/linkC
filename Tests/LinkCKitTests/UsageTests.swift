import XCTest
import Observation
import os
@testable import LinkCKit

/// The usage pipeline's pure core: transcript-line parsing. Lines come from claude's session
/// JSONL; only assistant messages carrying `usage` count, and sidechain (subagent) traffic is
/// flagged so context fill can ignore it while totals include it.
final class TranscriptUsageTests: XCTestCase {

    private let assistantLine = """
    {"type":"assistant","isSidechain":false,"timestamp":"2026-07-22T05:04:03.123Z",\
    "message":{"model":"claude-opus-4-8","usage":{"input_tokens":2,\
    "cache_read_input_tokens":182183,"cache_creation_input_tokens":475,"output_tokens":1182,\
    "cache_creation":{"ephemeral_1h_input_tokens":400,"ephemeral_5m_input_tokens":75}}}}
    """

    func testParsesAssistantUsageLine() throws {
        let u = try XCTUnwrap(TranscriptUsage.parseLine(assistantLine))
        XCTAssertEqual(u.model, "claude-opus-4-8")
        XCTAssertEqual(u.inputTokens, 2)
        XCTAssertEqual(u.cacheReadTokens, 182_183)
        XCTAssertEqual(u.cacheWrite5mTokens, 75)
        XCTAssertEqual(u.cacheWrite1hTokens, 400)
        XCTAssertEqual(u.outputTokens, 1182)
        XCTAssertFalse(u.isSidechain)
        XCTAssertEqual(u.contextTokens, 2 + 182_183 + 475)
        XCTAssertEqual(u.totalTokens, 2 + 182_183 + 475 + 1182)
        XCTAssertEqual(u.timestamp.timeIntervalSince1970, 1_784_696_643.123, accuracy: 0.01)
    }

    func testMissingCacheCreationBreakdownBillsTotalAsFiveMinute() throws {
        let line = """
        {"type":"assistant","timestamp":"2026-07-22T05:04:03Z",\
        "message":{"model":"claude-haiku-4-5","usage":{"input_tokens":10,\
        "cache_read_input_tokens":0,"cache_creation_input_tokens":500,"output_tokens":20}}}
        """
        let u = try XCTUnwrap(TranscriptUsage.parseLine(line))
        XCTAssertEqual(u.cacheWrite5mTokens, 500)
        XCTAssertEqual(u.cacheWrite1hTokens, 0)
        // Whole-second timestamp (no fractional part) must parse too.
        XCTAssertEqual(u.timestamp.timeIntervalSince1970, 1_784_696_643, accuracy: 0.5)
    }

    func testTheMessagesIdIsCarried() throws {
        XCTAssertNil(try XCTUnwrap(TranscriptUsage.parseLine(assistantLine)).messageId)
        let named = assistantLine.replacingOccurrences(of: #""message":{"#, with: #""message":{"id":"msg_1","#)
        XCTAssertEqual(try XCTUnwrap(TranscriptUsage.parseLine(named)).messageId, "msg_1")
    }

    func testSidechainFlagIsCarried() throws {
        let line = assistantLine.replacingOccurrences(of: "\"isSidechain\":false", with: "\"isSidechain\":true")
        let u = try XCTUnwrap(TranscriptUsage.parseLine(line))
        XCTAssertTrue(u.isSidechain)
    }

    func testNonAssistantMalformedAndUsagelessLinesAreNil() {
        XCTAssertNil(TranscriptUsage.parseLine(#"{"type":"user","message":{"content":"hi"}}"#))
        XCTAssertNil(TranscriptUsage.parseLine("not json at all"))
        XCTAssertNil(TranscriptUsage.parseLine(#"{"type":"assistant","timestamp":"2026-07-22T05:04:03Z","message":{"model":"claude-opus-4-8"}}"#))
        XCTAssertNil(TranscriptUsage.parseLine(""))
    }
}

/// Shared fixture builder for the usage math tests.
private func usage(
    at timestamp: Date = Date(timeIntervalSince1970: 1_784_696_643),
    model: String = "claude-opus-4-8",
    input: Int = 0, cacheRead: Int = 0, write5m: Int = 0, write1h: Int = 0, output: Int = 0,
    sidechain: Bool = false, id: String? = nil
) -> MessageUsage {
    MessageUsage(
        messageId: id, timestamp: timestamp, model: model, inputTokens: input, cacheReadTokens: cacheRead,
        cacheWrite5mTokens: write5m, cacheWrite1hTokens: write1h, outputTokens: output,
        isSidechain: sidechain
    )
}

/// The part of a transcript before the end that is read first: usage and the last title, whatever the chunks.
final class TranscriptHistoryTests: XCTestCase {
    private let file = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-history-\(UUID().uuidString).jsonl")
    override func tearDown() { try? FileManager.default.removeItem(at: file) }

    private func line(_ id: String, output: Int) -> String {
        #"{"type":"assistant","timestamp":"2026-07-22T05:00:00Z","message":{"id":"\#(id)","model":"claude-opus-4-8","usage":{"output_tokens":\#(output)}}}"#
    }

    func testItFindsUsageAndTheLastTitleWhateverTheChunks() async throws {
        // A tool result that quotes a transcript is no usage of its own.
        let quoted = #"{"type":"user","message":{"content":"{\"type\":\"assistant\",\"message\":{\"usage\":{\"output_tokens\":5}}}, héllo"}}"#
        let lines = [
            #"{"type":"ai-title","aiTitle":"First","sessionId":"s"}"#, line("a", output: 1), quoted, "", "not json \"usage\"",
            line("a", output: 1), #"{"type":"ai-title","aiTitle":"Second","sessionId":"s"}"#, line("b", output: 10),
        ]
        let before = lines.joined(separator: "\n")
        try Data((before + "\n" + line("later", output: 1000) + "\n").utf8).write(to: file)

        for chunk in [1, 7, 64, 300, 1 << 20] {
            for end in [before.utf8.count, before.utf8.count + 1] {
                let found = try await TranscriptHistory.read(path: file.path, upTo: UInt64(end), chunkSize: chunk)
                XCTAssertEqual(found.usages.map(\.outputTokens), [1, 1, 10], "in chunks of \(chunk) up to \(end)")
                XCTAssertEqual(found.usages.map(\.messageId), ["a", "a", "b"])
                XCTAssertEqual(found.title, "Second")
            }
        }
    }

    func testAFileThatIsGoneIsAnError() async {
        do {
            _ = try await TranscriptHistory.read(path: file.path, upTo: 10)
            XCTFail("nothing was there to read")
        } catch {}
    }
}

/// Dollar estimates come from a built-in $/MTok table; unknown models are excluded (nil),
/// never guessed — a wrong number is worse than none.
final class ModelPricingTests: XCTestCase {

    func testOpusCostArithmetic() throws {
        // Opus tier: in 5, out 25, cache read 0.50, write5m 6.25, write1h 10.00 per MTok.
        let u = usage(input: 1_000_000, cacheRead: 1_000_000, write5m: 1_000_000,
                      write1h: 1_000_000, output: 1_000_000)
        let cost = try XCTUnwrap(ModelPricing.cost(of: u))
        XCTAssertEqual(cost, 5 + 0.50 + 6.25 + 10 + 25, accuracy: 0.0001)
    }

    func testEachFamilyPrefixResolves() {
        for model in ["claude-fable-5", "claude-mythos-5", "claude-opus-4-8", "claude-opus-4-5",
                      "claude-sonnet-5", "claude-sonnet-4-6", "claude-haiku-4-5-20251001"] {
            XCTAssertNotNil(ModelPricing.cost(of: usage(model: model, input: 1)), model)
        }
    }

    func testUnknownModelIsNil() {
        XCTAssertNil(ModelPricing.cost(of: usage(model: "gpt-9", input: 1)))
        XCTAssertNil(ModelPricing.cost(of: usage(model: "claude-opus-4-1", input: 1)),
                     "opus 4.1 has different pricing than 4.5+ — must not match the 4.5–4.8 rows")
    }
}

/// Plan-window math: a ccusage-style 5h block (hour-floored start, reset 5h later) plus a
/// rolling 7-day total. Absolute numbers only — no invented percentages.
final class UsageWindowsTests: XCTestCase {

    // 2026-07-22 05:04:03 UTC — an arbitrary fixed "now".
    private let now = Date(timeIntervalSince1970: 1_784_696_643)
    private func minutesAgo(_ m: Double) -> Date { now.addingTimeInterval(-m * 60) }

    func testActiveBlockFloorsToHourAndSumsItsEntries() {
        // First activity 04:50 UTC → block start floors to 04:00, reset 09:00.
        let w = UsageWindows.compute([
            usage(at: minutesAgo(14), output: 100),
            usage(at: minutesAgo(4), output: 50),
        ], now: now)
        XCTAssertEqual(w.blockTokens, 150)
        // 04:00 UTC + 5h = 09:00 UTC = 1_784_710_800
        XCTAssertEqual(w.blockResetAt?.timeIntervalSince1970, 1_784_710_800)
        XCTAssertEqual(w.weekTokens, 150)
    }

    func testGapOverFiveHoursStartsANewBlock() {
        let w = UsageWindows.compute([
            usage(at: minutesAgo(6 * 60), output: 999),  // old burst, its block expired
            usage(at: minutesAgo(10), output: 25),        // fresh activity → new block
        ], now: now)
        XCTAssertEqual(w.blockTokens, 25, "the expired block's tokens must not leak in")
        XCTAssertEqual(w.weekTokens, 999 + 25)
    }

    func testNoRecentActivityMeansNoActiveBlock() {
        let w = UsageWindows.compute([usage(at: minutesAgo(9 * 60), output: 500)], now: now)
        XCTAssertEqual(w.blockTokens, 0)
        XCTAssertNil(w.blockResetAt)
        XCTAssertEqual(w.weekTokens, 500)
    }

    /// The CLI writes a message as one line per content block, each with the whole message's usage.
    func testAMessageOnSeveralLinesIsCountedOnce() {
        let w = UsageWindows.compute([
            usage(at: minutesAgo(3), output: 40, id: "b"),
            usage(at: minutesAgo(5), output: 100, id: "a"),
            usage(at: minutesAgo(4), output: 100, id: "a"),
            usage(at: minutesAgo(2), output: 7),
            usage(at: minutesAgo(1), output: 7),
        ], now: now)
        XCTAssertEqual(w.blockTokens, 100 + 40 + 7 + 7, "lines that name no message are counted each")
        XCTAssertEqual(w.weekTokens, w.blockTokens)
    }

    func testWeekWindowPrunesOlderEntries() {
        let w = UsageWindows.compute([
            usage(at: now.addingTimeInterval(-8 * 24 * 3600), output: 1000),  // beyond 7d
            usage(at: minutesAgo(30), output: 10),
        ], now: now)
        XCTAssertEqual(w.weekTokens, 10)
    }
}

/// Incremental transcript reading: remember a byte offset per file, hand back only complete
/// appended lines, and survive truncation. This is what makes "live" cheap.
final class TranscriptTailReaderTests: XCTestCase {

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-tail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func write(_ text: String, to name: String) throws -> String {
        let url = dir.appendingPathComponent(name)
        try text.data(using: .utf8)!.write(to: url)
        return url.path
    }

    private func append(_ text: String, to path: String) throws {
        let handle = FileHandle(forWritingAtPath: path)!
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: text.data(using: .utf8)!)
    }

    func testReadsAllThenOnlyAppended() throws {
        let path = try write("a\nb\n", to: "t.jsonl")
        let reader = TranscriptTailReader()
        XCTAssertEqual(reader.readNewLines(at: path), ["a", "b"])
        XCTAssertEqual(reader.readNewLines(at: path), [])
        try append("c\n", to: path)
        XCTAssertEqual(reader.readNewLines(at: path), ["c"])
    }

    func testPartialTrailingLineWithheldUntilComplete() throws {
        let path = try write("a\npart", to: "t.jsonl")
        let reader = TranscriptTailReader()
        XCTAssertEqual(reader.readNewLines(at: path), ["a"])
        try append("ial\n", to: path)
        XCTAssertEqual(reader.readNewLines(at: path), ["partial"])
    }

    func testTruncationResetsOffset() throws {
        let path = try write("aaaa\nbbbb\ncccc\n", to: "t.jsonl")
        let reader = TranscriptTailReader()
        _ = reader.readNewLines(at: path)
        _ = try write("x\n", to: "t.jsonl") // shrunk: offset now beyond EOF
        XCTAssertEqual(reader.readNewLines(at: path), ["x"])
    }

    func testFirstReadTailCapDropsLeadingPartialLine() throws {
        let path = try write("aaaaaaaaaa\nbbb\nccc\n", to: "t.jsonl")
        let reader = TranscriptTailReader()
        // Cap lands mid-"aaaaaaaaaa" — that partial line is dropped, complete ones kept.
        XCTAssertEqual(reader.readNewLines(at: path, firstReadTailCap: 9), ["bbb", "ccc"])
        try append("d\n", to: path)
        XCTAssertEqual(reader.readNewLines(at: path, firstReadTailCap: 9), ["d"],
                       "the cap applies only to a file's first read")
    }

    /// What a capped first read leaves out ends where its first line starts.
    func testACappedFirstReadSaysWhereItStarted() throws {
        let path = try write("first line\nsecond\nthird\n", to: "a.jsonl")
        let reader = TranscriptTailReader()
        let read = try reader.readNewLinesReportingErrors(at: path, firstReadTailCap: 9)
        XCTAssertEqual(read.lines, ["third"])
        XCTAssertEqual(read.skipped, UInt64("first line\nsecond\n".utf8.count))

        try append("fourth\n", to: path)
        let next = try reader.readNewLinesReportingErrors(at: path, firstReadTailCap: 9)
        XCTAssertEqual(next.lines, ["fourth"])
        XCTAssertEqual(next.skipped, 0, "only a first read leaves something out")

        // Cut short and written again, the file is new to the reader, and the cap holds for it too.
        _ = try write("0123456789\nab\n", to: "a.jsonl")
        let again = try reader.readNewLinesReportingErrors(at: path, firstReadTailCap: 5)
        XCTAssertEqual(again.lines, ["ab"])
        XCTAssertEqual(again.skipped, 11)
    }

    /// A line longer than the cap is not over yet: the cut is inside it, even inside a character of it. The reader
    /// waits for its end, and reads on from there.
    func testACappedFirstReadInsideAnUnfinishedLineWaitsForItsEnd() throws {
        for shift in ["", "x"] {
            let path = try write("first\n" + shift + String(repeating: "é", count: 20), to: "long\(shift).jsonl")
            let reader = TranscriptTailReader()
            XCTAssertEqual(try reader.readNewLinesReportingErrors(at: path, firstReadTailCap: 9), .nothing)
            try append("\nsecond\n", to: path)
            let read = try reader.readNewLinesReportingErrors(at: path, firstReadTailCap: 9)
            XCTAssertEqual(read.lines, ["second"])
            XCTAssertEqual(read.skipped, UInt64(("first\n" + shift + String(repeating: "é", count: 20) + "\n").utf8.count))
        }
    }

    func testMissingFileIsEmpty() {
        XCTAssertEqual(TranscriptTailReader().readNewLines(at: dir.appendingPathComponent("no.jsonl").path), [])
    }

    /// One reader watches several transcripts at once (one per live session) — each path's
    /// offset must advance on its own, never shared or confused with another's.
    func testTwoFilesThatBothFitTrackOffsetsIndependently() throws {
        let pathA = try write("a1\na2\n", to: "a.jsonl")
        let pathB = try write("b1\n", to: "b.jsonl")
        let reader = TranscriptTailReader()

        XCTAssertEqual(reader.readNewLines(at: pathA), ["a1", "a2"])
        XCTAssertEqual(reader.readNewLines(at: pathB), ["b1"])
        // Both already fully read: neither path's offset leaked into the other's.
        XCTAssertEqual(reader.readNewLines(at: pathA), [])
        XCTAssertEqual(reader.readNewLines(at: pathB), [])

        try append("a3\n", to: pathA)
        // Appending to A alone must not surface anything from B, and B must not re-surface a3.
        XCTAssertEqual(reader.readNewLines(at: pathB), [])
        XCTAssertEqual(reader.readNewLines(at: pathA), ["a3"])
    }

    /// A capped first read seeks to a raw byte offset with no notion of character boundaries.
    /// Padding with two-byte "é" characters up to a provably-odd byte offset forces the cut
    /// to land on a UTF-8 continuation byte, so the buffer can only decode once that byte is
    /// skipped rather than included.
    func testFirstReadTailCapSplittingAMultiByteCharacterStillYieldsTheLine() throws {
        let cap = 200
        var filler = String(repeating: "é", count: 150)  // 300 bytes, more than the cap
        let tail = "\nreal\n"

        func cutOffset(for filler: String) -> Int {
            let totalSize = filler.utf8.count + tail.utf8.count
            return totalSize - cap
        }

        if cutOffset(for: filler) % 2 == 0 {
            filler += "x"
        }
        let start = cutOffset(for: filler)
        XCTAssertEqual(start % 2, 1, "the cut offset must split a two-byte character")
        XCTAssertLessThan(start, filler.utf8.count, "the cut must land inside the filler run, not the tail")

        let fullText = filler + tail
        let fullBytes = Array(fullText.utf8)
        XCTAssertEqual((0x80...0xBF).contains(fullBytes[start]), true,
                       "the byte at the cut offset is a UTF-8 continuation byte, not a character start")

        let path = try write(fullText, to: "split.jsonl")
        let reader = TranscriptTailReader()
        XCTAssertEqual(reader.readNewLines(at: path, firstReadTailCap: cap), ["real"],
                       "a mid-character cut must not discard the whole buffer")
    }
}

/// Display formatting for the three usage surfaces — compact, deterministic.
final class UsageFormatTests: XCTestCase {

    func testTokens() {
        XCTAssertEqual(UsageFormat.tokens(0), "0")
        XCTAssertEqual(UsageFormat.tokens(950), "950")
        XCTAssertEqual(UsageFormat.tokens(12_400), "12.4k")
        XCTAssertEqual(UsageFormat.tokens(142_000), "142k")
        XCTAssertEqual(UsageFormat.tokens(3_140_000), "3.1M")
        XCTAssertEqual(UsageFormat.tokens(41_000_000), "41M")
    }

    func testDollars() {
        XCTAssertEqual(UsageFormat.dollars(1.874), "~$1.87")
        XCTAssertEqual(UsageFormat.dollars(0.002), "~$0.01", "positive sub-cent floors at one cent")
        XCTAssertEqual(UsageFormat.dollars(0), "~$0.00")
    }
}

/// The composed tracker: sessions bind to transcript files via hook events; reads are
/// incremental.
@MainActor
final class UsageTrackerTests: XCTestCase {

    nonisolated(unsafe) private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-usage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir.appendingPathComponent("proj-a"), withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func transcriptLine(
        at iso: String = "2026-07-22T05:00:00Z", output: Int, context: Int = 0, sidechain: Bool = false, id: String? = nil
    ) -> String {
        """
        {"type":"assistant","isSidechain":\(sidechain),"timestamp":"\(iso)",\
        "message":{\(id.map { #""id":"\#($0)","# } ?? "")"model":"claude-opus-4-8","usage":{"input_tokens":\(context),\
        "cache_read_input_tokens":0,"cache_creation_input_tokens":0,"output_tokens":\(output)}}}
        """
    }

    /// Waits for what is being read in the background for L1, which must be something.
    private func finishEarlierReads(_ tracker: UsageTracker, line: UInt = #line) async {
        let reads = tracker.earlierReads["L1"] ?? []
        XCTAssertFalse(reads.isEmpty, line: line)
        for read in reads { await read.value }
    }

    private func tracker(following path: String) -> UsageTracker {
        let tracker = UsageTracker()
        tracker.bind(sessionId: "L1", transcriptPath: path)
        tracker.refreshSession("L1")
        return tracker
    }

    /// The CLI writes a message as one line per content block, each with the whole message's usage.
    func testAMessageOnSeveralLinesIsCountedOnce() throws {
        let file = dir.appendingPathComponent("proj-a/session.jsonl")
        try Data((transcriptLine(output: 100, id: "a") + "\n" + transcriptLine(output: 100, id: "a") + "\n").utf8).write(to: file)
        let tracker = tracker(following: file.path)
        let once = try XCTUnwrap(tracker.sessionUsage("L1"))
        XCTAssertEqual(once.totalTokens, 100)

        // Its last block reaches the file after a refresh, together with the next message.
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((transcriptLine(output: 100, id: "a") + "\n" + transcriptLine(output: 100, id: "b") + "\n").utf8))
        try handle.close()
        tracker.refreshSession("L1")
        let both = try XCTUnwrap(tracker.sessionUsage("L1"))
        XCTAssertEqual(both.totalTokens, 200)
        XCTAssertEqual(both.cost, 2 * once.cost, accuracy: 1e-9)
    }

    /// Two sessions can hold the same message: one forked from the other starts with its history.
    func testEachSessionCountsItsOwnMessages() throws {
        let tracker = UsageTracker()
        for id in ["L1", "L2"] {
            let file = dir.appendingPathComponent("proj-a/\(id).jsonl")
            try Data((transcriptLine(output: 100, id: "a") + "\n").utf8).write(to: file)
            tracker.bind(sessionId: id, transcriptPath: file.path)
        }
        tracker.refreshAllSessions()
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 100)
        XCTAssertEqual(tracker.sessionUsage("L2")?.totalTokens, 100)
    }

    /// A conversation closed and resumed goes on in the transcript it had, under a new session.
    func testAResumedSessionHasTheUsageOfItsWholeTranscript() throws {
        let file = dir.appendingPathComponent("proj-a/session.jsonl")
        try Data((transcriptLine(output: 100, id: "a") + "\n").utf8).write(to: file)
        let tracker = tracker(following: file.path)
        tracker.unbind(sessionId: "L1")
        XCTAssertNil(tracker.sessionUsage("L1"))

        tracker.bind(sessionId: "L2", transcriptPath: file.path)
        tracker.refreshSession("L2")
        XCTAssertEqual(tracker.sessionUsage("L2")?.totalTokens, 100)
    }

    private let filler = #"{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t","content":"\#(String(repeating: "x", count: 100_000))"}]}}"# + "\n"

    /// Transcripts run past 400 MB, and the first hook event of a resumed conversation meets the whole of it on the
    /// main thread. Its end says what the session is doing; only totals and the title need the rest.
    func testALongTranscriptIsReadAtItsEndFirstAndTheRestInTheBackground() async throws {
        let file = dir.appendingPathComponent("proj-a/session.jsonl")
        let title = #"{"type":"ai-title","aiTitle":"Named long ago","sessionId":"s"}"# + "\n"
        let step = #"{"type":"assistant","timestamp":"2026-07-22T05:00:00Z","message":{"content":[{"type":"tool_use","id":"t","name":"Read","input":{"file_path":"/p/A.swift"}}]}}"# + "\n"
        let long = String(repeating: filler, count: UsageTracker.firstRead / filler.utf8.count + 1)
        // `b` has a line on each side of the cut.
        let text = title + transcriptLine(output: 1, id: "a") + "\n" + transcriptLine(output: 10, id: "b") + "\n" + long
            + transcriptLine(output: 10, id: "b") + "\n" + transcriptLine(output: 100, id: "c") + "\n" + step
        try Data(text.utf8).write(to: file)

        let tracker = tracker(following: file.path)
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 110, "the end is counted at once, the rest is not waited for")
        XCTAssertNotNil(tracker.sessionActivity("L1"))
        XCTAssertNil(tracker.sessionTitle("L1"))

        await finishEarlierReads(tracker)
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 111)
        XCTAssertEqual(tracker.sessionTitle("L1"), "Named long ago")
    }

    /// A title at the end is newer than any before it, and a session that is gone takes nothing in.
    func testWhatTheBackgroundFindsNeverReplacesWhatIsNewer() async throws {
        let file = dir.appendingPathComponent("proj-a/session.jsonl")
        func title(_ name: String) -> String { #"{"type":"ai-title","aiTitle":"\#(name)","sessionId":"s"}"# + "\n" }
        let long = String(repeating: filler, count: UsageTracker.firstRead / filler.utf8.count + 1)
        try Data((title("Old") + transcriptLine(output: 1, id: "a") + "\n" + long + title("New")).utf8).write(to: file)

        let tracker = tracker(following: file.path)
        await finishEarlierReads(tracker)
        XCTAssertEqual(tracker.sessionTitle("L1"), "New")
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 1)

        tracker.unbind(sessionId: "L1")
        tracker.bind(sessionId: "L1", transcriptPath: file.path)
        tracker.refreshSession("L1")
        let reads = tracker.earlierReads["L1"] ?? []
        XCTAssertFalse(reads.isEmpty)
        tracker.unbind(sessionId: "L1")
        for read in reads { await read.value }
        XCTAssertNil(tracker.sessionUsage("L1"))
        XCTAssertNil(tracker.sessionTitle("L1"))
    }

    /// A session that goes on in another transcript has that one's title, wherever in it the title is.
    func testATitleOfTheTranscriptBeforeGivesWay() async throws {
        func title(_ name: String) -> String { #"{"type":"ai-title","aiTitle":"\#(name)","sessionId":"s"}"# + "\n" }
        let first = dir.appendingPathComponent("proj-a/first.jsonl"), second = dir.appendingPathComponent("proj-a/second.jsonl")
        try Data((title("First") + transcriptLine(output: 1, id: "a") + "\n").utf8).write(to: first)
        let long = String(repeating: filler, count: UsageTracker.firstRead / filler.utf8.count + 1)
        try Data((title("Second") + transcriptLine(output: 10, id: "b") + "\n" + long).utf8).write(to: second)

        let tracker = tracker(following: first.path)
        XCTAssertEqual(tracker.sessionTitle("L1"), "First")
        tracker.bind(sessionId: "L1", transcriptPath: second.path)
        tracker.refreshSession("L1")
        await finishEarlierReads(tracker)
        XCTAssertEqual(tracker.sessionTitle("L1"), "Second")
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 11)
    }

    /// Another file in the transcript's place is read from its start, however long it is. What was
    /// spent stays spent, and what both files hold is counted once.
    func testAReplacedTranscriptIsReadFromItsStart() throws {
        let file = dir.appendingPathComponent("proj-a/session.jsonl")
        try Data((transcriptLine(output: 1, id: "a") + "\n" + transcriptLine(output: 10, id: "b") + "\n").utf8).write(to: file)
        let tracker = tracker(following: file.path)
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 11)

        let lines = [("a", 1), ("c", 100), ("d", 1000)].map { transcriptLine(output: $0.1, id: $0.0) + "\n" }
        try Data(lines.joined().utf8).write(to: file, options: .atomic)
        tracker.refreshSession("L1")
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 1111)

        // So is one that comes after the transcript was gone for a while.
        try FileManager.default.removeItem(at: file)
        tracker.refreshSession("L1")
        let more = [("e", 10_000), ("f", 100_000), ("g", 1_000_000), ("h", 10_000_000)].map { transcriptLine(output: $0.1, id: $0.0) + "\n" }
        try Data(more.joined().utf8).write(to: file)
        tracker.refreshSession("L1")
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, 11_111_111)
    }

    func testSessionUsageAccumulatesAcrossRefreshes() throws {
        let path = dir.appendingPathComponent("proj-a/session.jsonl").path
        let lines = [
            transcriptLine(at: "2026-07-22T05:00:00Z", output: 100, context: 50_000),
            transcriptLine(at: "2026-07-22T05:01:00Z", output: 30, context: 9_999_999, sidechain: true),
            transcriptLine(at: "2026-07-22T05:02:00Z", output: 200, context: 60_000),
        ].joined(separator: "\n") + "\n"
        try lines.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))

        let tracker = UsageTracker()
        tracker.bind(sessionId: "L1", transcriptPath: path)
        tracker.refreshSession("L1")

        let s = try XCTUnwrap(tracker.sessionUsage("L1"))
        // Totals include the sidechain — its tokens are real spend.
        XCTAssertEqual(s.totalTokens, (50_000 + 100) + (9_999_999 + 30) + (60_000 + 200))
        XCTAssertGreaterThan(s.cost, 0)

        // Incremental: appending another line updates on the next refresh.
        let handle = FileHandle(forWritingAtPath: path)!
        try handle.seekToEnd()
        try handle.write(contentsOf: (transcriptLine(at: "2026-07-22T05:03:00Z", output: 5, context: 70_000) + "\n").data(using: .utf8)!)
        try handle.close()
        tracker.refreshSession("L1")
        XCTAssertEqual(tracker.sessionUsage("L1")?.totalTokens, s.totalTokens + 70_000 + 5)
    }

    func testSessionAgentsSurfaceFromTranscript() throws {
        let path = dir.appendingPathComponent("proj-a/agents.jsonl").path
        let lines = """
        {"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[{"type":"tool_use","id":"toolu_X","name":"Agent","input":{"description":"Map the code","subagent_type":"Explore"}}]}}
        {"type":"user","timestamp":"2026-07-23T04:00:01Z","message":{"content":[{"type":"tool_result","tool_use_id":"toolu_X","content":[{"type":"text","text":"Async agent launched successfully."}]}]}}
        """ + "\n"
        try lines.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))

        let tracker = UsageTracker()
        tracker.bind(sessionId: "L9", transcriptPath: path)
        tracker.refreshSession("L9")

        let agents = tracker.sessionAgents("L9")
        XCTAssertEqual(agents.map(\.description), ["Map the code"])
        XCTAssertTrue(agents[0].isRunning, "async launch metadata is not completion")

        let handle = FileHandle(forWritingAtPath: path)!
        try handle.seekToEnd()
        let done = """
        {"type":"user","timestamp":"2026-07-23T04:06:00Z","message":{"content":"<task-notification>\\n<tool-use-id>toolu_X</tool-use-id>\\n<result>found it</result>"}}
        """ + "\n"
        try handle.write(contentsOf: done.data(using: .utf8)!)
        try handle.close()
        tracker.refreshSession("L9")
        XCTAssertFalse(tracker.sessionAgents("L9")[0].isRunning)
        XCTAssertEqual(tracker.sessionAgents("L9")[0].resultText, "found it")
    }

    /// A time on the day the fixtures' transcripts were written, so a spawn in one is minutes old, not stale.
    private func july23(_ time: String) throws -> Date {
        try Date("2026-07-23T\(time)Z", strategy: .iso8601)
    }

    /// The count every view reads: the subagents running now, back to zero when they complete or the
    /// turn boundary sweeps the ones that never reported back.
    func testRunningSubagentsCountsThoseStillRunningAndFallsToZero() throws {
        let path = dir.appendingPathComponent("proj-a/running.jsonl").path
        func spawn(_ id: String, _ description: String) -> String {
            """
            {"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[{"type":"tool_use","id":"\(id)","name":"Agent","input":{"description":"\(description)","subagent_type":"Explore"}}]}}
            """ + "\n"
        }
        try (spawn("toolu_A", "Map the code") + spawn("toolu_B", "Read the docs")).data(using: .utf8)!
            .write(to: URL(fileURLWithPath: path))

        let tracker = UsageTracker()
        XCTAssertEqual(tracker.runningSubagents("L7"), 0, "a session nothing is known of has none")
        tracker.bind(sessionId: "L7", transcriptPath: path)
        tracker.refreshSession("L7")
        XCTAssertEqual(tracker.runningSubagents("L7", now: try july23("04:01:00")), 2)

        let handle = FileHandle(forWritingAtPath: path)!
        try handle.seekToEnd()
        try handle.write(contentsOf: """
        {"type":"user","timestamp":"2026-07-23T04:06:00Z","message":{"content":"<task-notification>\\n<tool-use-id>toolu_A</tool-use-id>\\n<result>done</result>"}}
        """.appending("\n").data(using: .utf8)!)
        try handle.close()
        tracker.refreshSession("L7")
        XCTAssertEqual(tracker.runningSubagents("L7", now: try july23("04:07:00")), 1, "a completion takes one off the count")

        tracker.sweepAgents("L7")
        XCTAssertEqual(tracker.runningSubagents("L7", now: try july23("04:07:00")), 0, "a swept run no longer counts")
    }

    /// When the last subagent ended, for the worker reaper's idle clock: nil while one runs or none ever did.
    func testSubagentsEndedAtIsWhenTheLastOneEnded() throws {
        let path = dir.appendingPathComponent("proj-a/ended.jsonl").path
        func spawn(_ id: String) -> String {
            """
            {"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[{"type":"tool_use","id":"\(id)","name":"Agent","input":{"description":"job","subagent_type":"Explore"}}]}}
            """ + "\n"
        }
        func done(_ id: String, at time: String) -> String {
            """
            {"type":"user","timestamp":"2026-07-23T\(time)Z","message":{"content":"<task-notification>\\n<tool-use-id>\(id)</tool-use-id>\\n<result>ok</result>"}}
            """ + "\n"
        }
        try (spawn("toolu_A") + spawn("toolu_B")).data(using: .utf8)!.write(to: URL(fileURLWithPath: path))

        let tracker = UsageTracker()
        XCTAssertNil(tracker.subagentsEndedAt("L8"), "nothing is known of the session")
        tracker.bind(sessionId: "L8", transcriptPath: path)
        tracker.refreshSession("L8")
        XCTAssertNil(tracker.subagentsEndedAt("L8", now: try july23("04:01:00")), "two still run")

        let handle = FileHandle(forWritingAtPath: path)!
        try handle.seekToEnd()
        try handle.write(contentsOf: done("toolu_A", at: "04:05:00").data(using: .utf8)!)
        tracker.refreshSession("L8")
        XCTAssertNil(tracker.subagentsEndedAt("L8", now: try july23("04:06:00")), "one still runs")

        try handle.write(contentsOf: done("toolu_B", at: "04:09:00").data(using: .utf8)!)
        try handle.close()
        tracker.refreshSession("L8")
        XCTAssertEqual(tracker.runningSubagents("L8"), 0)
        let ended = try XCTUnwrap(tracker.subagentsEndedAt("L8"))
        XCTAssertEqual(ended, try Date("2026-07-23T04:09:00Z", strategy: .iso8601), "the last one's end, not the first's")
    }

    func testASweepEndsTheRunsAtTheSweepTime() throws {
        let path = dir.appendingPathComponent("proj-a/swept.jsonl").path
        let spawn = """
        {"type":"assistant","timestamp":"2026-07-23T04:00:00Z","message":{"content":[{"type":"tool_use","id":"toolu_S","name":"Agent","input":{"description":"job","subagent_type":"Explore"}}]}}

        """
        try spawn.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))
        let tracker = UsageTracker()
        tracker.bind(sessionId: "L6", transcriptPath: path)
        tracker.refreshSession("L6")
        let sweptAt = Date(timeIntervalSince1970: 2_000_000_000)
        tracker.sweepAgents("L6", at: sweptAt)
        XCTAssertEqual(tracker.subagentsEndedAt("L6"), sweptAt)
    }

    /// A subscript write to an Observation-tracked dictionary notifies observers even when
    /// the value is equal. An unchanged refresh must not re-write accumulators, assemblers,
    /// activities, or titles, so open views observing them do not invalidate.
    func testUnchangedRefreshLeavesObservedValuesUntouched() throws {
        let path = dir.appendingPathComponent("proj-a/session.jsonl").path
        let line = transcriptLine(at: "2026-07-22T05:00:00Z", output: 100, context: 50_000) + "\n"
        try line.data(using: .utf8)!.write(to: URL(fileURLWithPath: path))

        let tracker = UsageTracker()
        tracker.bind(sessionId: "L1", transcriptPath: path)
        tracker.refreshSession("L1")

        let fired = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = tracker.sessionUsage("L1")
            _ = tracker.sessionAgents("L1")
            _ = tracker.sessionActivity("L1")
            _ = tracker.sessionTitle("L1")
        } onChange: {
            fired.withLock { $0 += 1 }
        }

        // Unchanged refresh: no new lines added to transcript.
        tracker.refreshSession("L1")
        XCTAssertEqual(fired.withLock { $0 }, 0, "an unchanged refresh must not notify Observation")

        // Changed refresh: appending a line must notify observers.
        let handle = FileHandle(forWritingAtPath: path)!
        try handle.seekToEnd()
        try handle.write(contentsOf: (transcriptLine(at: "2026-07-22T05:01:00Z", output: 50, context: 55_000) + "\n").data(using: .utf8)!)
        try handle.close()

        let firedAfterChange = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = tracker.sessionUsage("L1")
            _ = tracker.sessionAgents("L1")
            _ = tracker.sessionActivity("L1")
            _ = tracker.sessionTitle("L1")
        } onChange: {
            firedAfterChange.withLock { $0 += 1 }
        }

        tracker.refreshSession("L1")
        XCTAssertEqual(firedAfterChange.withLock { $0 }, 1, "a changed refresh must notify Observation")
    }

    /// SweepAgents must not notify observers when there are no active agent runs or activity.
    func testUnchangedSweepAgentsLeavesObservedValuesUntouched() throws {
        let path = dir.appendingPathComponent("proj-a/empty.jsonl").path
        try "".data(using: .utf8)!.write(to: URL(fileURLWithPath: path))

        let tracker = UsageTracker()
        tracker.bind(sessionId: "L1", transcriptPath: path)
        tracker.refreshSession("L1")

        let fired = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = tracker.sessionAgents("L1")
            _ = tracker.sessionActivity("L1")
        } onChange: {
            fired.withLock { $0 += 1 }
        }

        tracker.sweepAgents("L1")
        XCTAssertEqual(fired.withLock { $0 }, 0, "an unchanged sweep must not notify Observation")
    }
}
