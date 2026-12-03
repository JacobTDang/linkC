import XCTest
@testable import LinkCKit

final class CodexUsageReaderTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func write(_ name: String, _ lines: [String], modified: Date) throws {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
    }

    private let record = """
    {"timestamp":"2026-09-12T21:09:02.650Z","type":"event_msg","ordinal":46,"payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":210936}},"rate_limits":{"limit_id":"codex","primary":{"used_percent":23.0,"window_minutes":300,"resets_at":1789200270},"secondary":{"used_percent":39.0,"window_minutes":10080,"resets_at":1789500060},"plan_type":"plus"}}}
    """

    func testItReadsTheNewestFileThatCarriesLimits() throws {
        try write("rollout-old.jsonl", ["{\"type\":\"other\"}"], modified: Date().addingTimeInterval(-7200))
        try write("rollout-new.jsonl", ["{\"type\":\"other\"}", record], modified: Date())

        let usage = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertNil(usage.unavailableReason)
        XCTAssertEqual(usage.planType, "plus")
        XCTAssertEqual(usage.windows.count, 2)
        XCTAssertEqual(usage.windows[0].label, "5h")
        XCTAssertEqual(usage.windows[0].usedPercent, 23.0)
        XCTAssertEqual(usage.windows[0].resetsAt, Date(timeIntervalSince1970: 1789200270))
        XCTAssertEqual(usage.windows[1].label, "7d")
        XCTAssertEqual(usage.windows[1].usedPercent, 39.0)
    }

    func testItTakesTheLastRecordInAFile() throws {
        let later = record.replacingOccurrences(of: "\"used_percent\":23.0", with: "\"used_percent\":44.0")
        try write("rollout-a.jsonl", [record, later], modified: Date())
        XCTAssertEqual(CodexUsageReader(sessionsDirectory: dir).read().windows[0].usedPercent, 44.0)
    }

    /// A used percent outside 0–100, or no number at all, is no limit reading: it is said, never
    /// shown, and never handed to the rows, where rounding 1e30 to a whole percent traps.
    func testAUsedPercentOutsideZeroToAHundredIsSaidNotShown() throws {
        let huge = record.replacingOccurrences(of: "\"used_percent\":23.0", with: "\"used_percent\":1e30")
        try write("rollout-a.jsonl", [huge], modified: Date())

        let usage = CodexUsageReader(sessionsDirectory: dir).read()

        XCTAssertTrue(usage.windows.isEmpty)
        XCTAssertEqual(usage.unavailableReason.map { $0.contains("1e+30 is not a percentage from 0 to 100") }, true,
                       usage.unavailableReason ?? "no reason")
    }

    /// A record whose figure is out of range is a record linkC could not read, so it is a failed read
    /// the usage list shows as an error, whichever window carries the figure.
    func testARecordWithAnOutOfRangeFigureIsAFailedRead() throws {
        let figures = [("\"used_percent\":23.0", "\"used_percent\":1e30"),
                       ("\"used_percent\":39.0", "\"used_percent\":250.0")]
        for (original, replacement) in figures {
            try write("rollout-a.jsonl", [record.replacingOccurrences(of: original, with: replacement)], modified: Date())

            let usage = CodexUsageReader(sessionsDirectory: dir).read()

            XCTAssertTrue(usage.readFailed, replacement)
            XCTAssertTrue(usage.windows.isEmpty, replacement)
            XCTAssertEqual(usage.unavailableReason?.hasPrefix("the newest rate-limit record cannot be read — "), true,
                           usage.unavailableReason ?? "no reason")
        }
    }

    func testEachFailureModeNamesItself() throws {
        let missing = CodexUsageReader(sessionsDirectory: dir.appendingPathComponent("nope")).read()
        XCTAssertNotNil(missing.unavailableReason)
        XCTAssertTrue(missing.windows.isEmpty)

        let empty = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertNotNil(empty.unavailableReason, "a directory with no rollout files says so")

        try write("rollout-a.jsonl", ["{\"type\":\"other\"}"], modified: Date())
        let noLimits = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertNotNil(noLimits.unavailableReason,
                        "files with no rate-limit record say so")

        // Each situation gets its own sentence — not just "something went wrong" three times.
        XCTAssertNotEqual(missing.unavailableReason, empty.unavailableReason)
        XCTAssertNotEqual(empty.unavailableReason, noLimits.unavailableReason)
        XCTAssertNotEqual(missing.unavailableReason, noLimits.unavailableReason)
        XCTAssertEqual(missing.unavailableReason, "no ~/.codex/sessions directory")
        XCTAssertEqual(empty.unavailableReason, "no session records found")
        XCTAssertEqual(noLimits.unavailableReason, "no rate-limit record in the 5 newest sessions")
    }

    /// A rate-limit record the reader cannot decode is a failed read, which the usage list shows as an
    /// error. A missing directory, no records, or no rate-limit record is only nothing to show.
    func testOnlyAnUnreadableRecordIsAFailedRead() throws {
        XCTAssertFalse(CodexUsageReader(sessionsDirectory: dir.appendingPathComponent("nope")).read().readFailed)
        XCTAssertFalse(CodexUsageReader(sessionsDirectory: dir).read().readFailed)

        try write("rollout-a.jsonl", ["{\"type\":\"other\"}"], modified: Date())
        XCTAssertFalse(CodexUsageReader(sessionsDirectory: dir).read().readFailed)

        try write("rollout-b.jsonl", ["{\"payload\":{\"rate_limits\":\"not a record\"}}"], modified: Date())
        let malformed = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertTrue(malformed.readFailed)
        XCTAssertEqual(malformed.unavailableReason, "rate-limit record could not be read")
        XCTAssertTrue(malformed.windows.isEmpty)
    }

    /// A rollout the reader cannot open is not "no record": the usage list must say it could not read
    /// it, naming the file and why, not show nothing.
    func testAFileThatCannotBeOpenedIsAFailedReadNamingFileAndError() throws {
        try write("rollout-a.jsonl", [record], modified: Date())
        let file = dir.appendingPathComponent("rollout-a.jsonl")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: file.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path) }

        let usage = CodexUsageReader(sessionsDirectory: dir).read()

        XCTAssertTrue(usage.readFailed)
        XCTAssertTrue(usage.windows.isEmpty)
        let reason = usage.unavailableReason ?? "no reason"
        XCTAssertTrue(reason.contains(file.path), reason)
        XCTAssertTrue(reason.contains("permission"), reason)
    }

    /// Bytes that are not UTF-8 are a file the reader cannot read, whatever else the file holds.
    func testAFileThatIsNotUTF8IsAFailedReadNamingTheFile() throws {
        let url = dir.appendingPathComponent("rollout-a.jsonl")
        try (Data(record.utf8) + Data([0x0A, 0xFF, 0xFE, 0x0A])).write(to: url)

        let usage = CodexUsageReader(sessionsDirectory: dir).read()

        XCTAssertTrue(usage.readFailed)
        XCTAssertTrue(usage.windows.isEmpty)
        let reason = usage.unavailableReason ?? "no reason"
        XCTAssertTrue(reason.contains(url.path), reason)
        XCTAssertTrue(reason.contains("UTF-8"), reason)
    }

    /// A folder that cannot be listed hides the rollouts in it, so it is a failed read naming the folder.
    func testAFolderThatCannotBeListedIsAFailedReadNamingIt() throws {
        try write("2026/09/26/rollout-a.jsonl", [record], modified: Date())
        let day = dir.appendingPathComponent("2026/09/26")
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: day.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: day.path) }

        let usage = CodexUsageReader(sessionsDirectory: dir).read()

        XCTAssertTrue(usage.readFailed)
        XCTAssertTrue(usage.windows.isEmpty)
        let reason = usage.unavailableReason ?? "no reason"
        XCTAssertTrue(reason.contains(day.path), reason)
        XCTAssertTrue(reason.contains("permission"), reason)
    }

    func testTheSessionsFolderItselfThatCannotBeListedIsAFailedRead() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }

        let usage = CodexUsageReader(sessionsDirectory: dir).read()

        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason?.contains(dir.path), true, usage.unavailableReason ?? "no reason")
    }

    func testAReadableRecordIsNotAFailedRead() throws {
        try write("rollout-a.jsonl", [record], modified: Date())
        XCTAssertFalse(CodexUsageReader(sessionsDirectory: dir).read().readFailed)
    }

    func testARecordNearTheTailBoundaryIsStillFound() throws {
        let filler = String(repeating: "{\"type\":\"filler\"}\n", count: 4000)
        try write("rollout-big.jsonl", [filler, record], modified: Date())
        XCTAssertEqual(CodexUsageReader(sessionsDirectory: dir).read().windows.first?.usedPercent, 23.0)
    }

    /// The 64 KB tail read seeks to a raw byte offset that has no idea where character
    /// boundaries fall. Padding the file with two-byte "é" characters up to a byte offset
    /// that is provably odd forces the cut to land on a UTF-8 continuation byte — the tail
    /// buffer can only decode once that byte is skipped, not before.
    func testATailCutInsideAMultiByteCharacterStillFindsTheRecord() throws {
        let tailCap = 64 * 1024
        var filler = String(repeating: "é", count: tailCap)
        let recordLine = record + "\n"

        func cutOffset(for filler: String) -> Int {
            let totalSize = (filler + "\n").utf8.count + recordLine.utf8.count
            return totalSize - tailCap
        }

        // Each "é" is exactly two UTF-8 bytes (0xC3 0xA9); the run starts at byte 0, so an
        // odd cut offset always lands on the second byte of some "é" — a continuation byte,
        // never a valid decode start. Nudge the filler by one ASCII byte if parity is wrong.
        if cutOffset(for: filler) % 2 == 0 {
            filler += "x"
        }
        let start = cutOffset(for: filler)
        XCTAssertEqual(start % 2, 1, "the cut offset must split a two-byte character")
        XCTAssertLessThan(start, filler.utf8.count, "the cut must land inside the filler run, not the record")

        let fullText = filler + "\n" + recordLine
        let fullBytes = Array(fullText.utf8)
        XCTAssertEqual((0x80...0xBF).contains(fullBytes[start]), true,
                       "the byte at the cut offset is a UTF-8 continuation byte, not a character start")

        let url = dir.appendingPathComponent("rollout-split.jsonl")
        try Data(fullBytes).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)

        let usage = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertNil(usage.unavailableReason, "a mid-character cut must not be mistaken for a missing record")
        XCTAssertEqual(usage.windows.first?.usedPercent, 23.0)
    }

    private let nullWindowRecord = """
    {"timestamp":"2026-09-12T21:09:05.000Z","type":"event_msg","ordinal":48,"payload":{"type":"token_count","info":{"total_token_usage":{"total_tokens":210940}},"rate_limits":{"limit_id":"codex","primary":null,"secondary":null,"plan_type":"plus"}}}
    """

    func testANullWindowRecordDoesNotHideTheLastRealReading() throws {
        let populated = record
            .replacingOccurrences(of: "\"used_percent\":23.0", with: "\"used_percent\":22.0")
            .replacingOccurrences(of: "\"used_percent\":39.0", with: "\"used_percent\":100.0")
        try write("rollout-a.jsonl", [populated, nullWindowRecord, nullWindowRecord], modified: Date())

        let usage = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertNil(usage.unavailableReason)
        XCTAssertEqual(usage.windows.count, 2)
        XCTAssertEqual(usage.windows[0].label, "5h")
        XCTAssertEqual(usage.windows[0].usedPercent, 22.0)
        XCTAssertEqual(usage.windows[1].label, "7d")
        XCTAssertEqual(usage.windows[1].usedPercent, 100.0)
    }

    func testAFileWithOnlyNullWindowRecordsFallsThroughToTheNextFile() throws {
        try write("rollout-new.jsonl", [nullWindowRecord, nullWindowRecord], modified: Date())
        try write("rollout-old.jsonl", [record], modified: Date().addingTimeInterval(-7200))

        let usage = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertNil(usage.unavailableReason)
        XCTAssertEqual(usage.windows.first?.usedPercent, 23.0)
    }

    func testScanIsLimitedToNewestDayFoldersAndIgnoresOlderDayFolders() throws {
        let oldRecord = record.replacingOccurrences(of: "\"used_percent\":23.0", with: "\"used_percent\":10.0")
        let newRecord = record.replacingOccurrences(of: "\"used_percent\":23.0", with: "\"used_percent\":77.0")

        // An older day folder has a file with a newer mtime (e.g. touched or future clock).
        // If the entire tree were enumerated and statted, this old file would be picked.
        try write("2026/08/01/rollout-old.jsonl", [oldRecord], modified: Date().addingTimeInterval(3600))

        // Newer day folder with normal mtime.
        for i in 1...5 {
            try write("2026/09/26/rollout-\(i).jsonl", [newRecord], modified: Date().addingTimeInterval(Double(-i)))
        }

        let usage = CodexUsageReader(sessionsDirectory: dir).read()
        XCTAssertNil(usage.unavailableReason)
        XCTAssertEqual(usage.windows.first?.usedPercent, 77.0)
    }
}
