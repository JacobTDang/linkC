import XCTest
@testable import LinkCKit

/// The readers that ask an agent's own CLI how much it has used: agy and OpenCode. The CLI is never run: each
/// test hands the reader a runner that answers with what the CLI printed, or failed with.
final class CLIUsageReaderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    /// What a reader asked its runner, and what that runner answers.
    private final class Runner: @unchecked Sendable {
        typealias Call = (executable: String, arguments: [String], environment: [String: String], timeout: TimeInterval)

        private let lock = NSLock()
        private var _calls: [Call] = []
        private let answer: @Sendable () throws -> ProcessResult

        init(_ answer: @escaping @Sendable () throws -> ProcessResult) { self.answer = answer }

        convenience init(stdout: String, stderr: String = "", status: Int32 = 0) {
            self.init { ProcessResult(status: status, stdout: stdout, stderr: stderr) }
        }

        var calls: [Call] { lock.withLock { _calls } }

        var run: UsageCommandRunner {
            { [self] executable, arguments, environment, timeout in
                lock.withLock { _calls.append((executable, arguments, environment, timeout)) }
                return try answer()
            }
        }
    }

    private func fixture(_ name: String) throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json"), name)
        return try String(contentsOf: url, encoding: .utf8)
    }

    // MARK: - agy

    private func agy(_ runner: Runner, executable: String? = "/fake/bin/agy") -> AgentUsage {
        AgyUsageReader(executable: executable, run: runner.run).read(now: now)
    }

    func testAgyReadsBothBucketsOfItsOwnOutput() throws {
        let runner = Runner(stdout: try fixture("usage-agy-1.5.26"))
        let usage = agy(runner)

        XCTAssertNil(usage.unavailableReason)
        XCTAssertFalse(usage.readFailed)
        XCTAssertEqual(usage.agent, .agy)
        XCTAssertEqual(usage.planType, "Gemini Models")
        XCTAssertEqual(usage.observedAt, now)
        let byLabel = Dictionary(uniqueKeysWithValues: usage.windows.map { ($0.label, $0) })
        XCTAssertEqual(Set(byLabel.keys), ["5h", "7d"], "the weekly bucket takes the label codex and claude use")
        XCTAssertEqual(byLabel["5h"]?.usedPercent, 0)
        XCTAssertEqual(try XCTUnwrap(byLabel["7d"]?.usedPercent), 5.97012, accuracy: 0.0001)
        XCTAssertEqual(byLabel["5h"]?.resetsAt, Date(timeIntervalSince1970: 1_796_774_919))
        XCTAssertEqual(byLabel["7d"]?.resetsAt, Date(timeIntervalSince1970: 1_797_236_815))
        XCTAssertEqual(usage.windows.map(\.tokens), [nil, nil])
        XCTAssertEqual(usage.windows.map(\.group), [nil, nil], "one group needs no tag to tell its windows apart")
    }

    private let twoGroups = """
        {"command":{"data":{"groups":[
        {"name":"Gemini Models","buckets":[
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.9,"reset_time":"2026-12-14T08:26:55Z"},
        {"id":"gemini-5h","window":"5h","remaining_fraction":1,"reset_time":"2026-12-09T00:08:39Z"}]},
        {"name":"Claude Models","buckets":[
        {"id":"claude-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-12-13T08:26:55Z"},
        {"id":"claude-5h","window":"5h","remaining_fraction":0.75,"reset_time":"2026-12-09T01:08:39Z"}]}]}}}
        """

    /// Two groups each have a 5h and a weekly window: merged, they would read as `5h, 5h, wk, wk` with nothing
    /// to say which is which, so each window keeps the group it came from.
    func testAgyWithTwoGroupsKeepsEachWindowWithItsGroup() {
        let usage = agy(Runner(stdout: twoGroups))
        XCTAssertFalse(usage.readFailed)
        XCTAssertEqual(usage.windows.map { "\($0.group ?? "-") \($0.label)" },
                       ["Gemini Models 7d", "Gemini Models 5h", "Claude Models 7d", "Claude Models 5h"])
        XCTAssertEqual(usage.windows.map { Int(($0.usedPercent ?? -1).rounded()) }, [10, 0, 50, 25])
        XCTAssertEqual(usage.planType, "Gemini Models, Claude Models")
    }

    func testAgyGroupWithNoBucketsDoesNotMakeTheOtherGroupNeedATag() {
        let usage = agy(Runner(stdout: """
            {"command":{"data":{"groups":[{"name":"Empty","buckets":[]},{"name":"Gemini Models","buckets":[
            {"id":"a","window":"5h","remaining_fraction":0.5}]}]}}}
            """))
        XCTAssertEqual(usage.windows.map(\.group), [nil])
    }

    func testAgyGroupWithoutANameAmongSeveralIsAFailedRead() {
        let usage = agy(Runner(stdout: """
            {"command":{"data":{"groups":[
            {"name":"Gemini Models","buckets":[{"id":"a","window":"5h","remaining_fraction":0.5}]},
            {"buckets":[{"id":"b","window":"5h","remaining_fraction":0.5}]}]}}}
            """))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "agy usage has several groups and group 2 has no name")
    }

    func testAgyIsRunAsUsageJsonWithATenSecondLimit() throws {
        let runner = Runner(stdout: try fixture("usage-agy-1.5.26"))
        _ = agy(runner)
        XCTAssertEqual(runner.calls.count, 1)
        XCTAssertEqual(runner.calls.first?.executable, "/fake/bin/agy")
        XCTAssertEqual(runner.calls.first?.arguments, ["usage", "--json"])
        XCTAssertEqual(runner.calls.first?.timeout, 10)
    }

    func testAgyWithOneBucketGivesTheOneWindow() {
        let usage = agy(Runner(stdout: """
            {"command":{"data":{"groups":[{"name":"Gemini Models","buckets":[
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.25,"reset_time":"2026-12-09T00:08:39Z"}]}]}}}
            """))
        XCTAssertFalse(usage.readFailed)
        XCTAssertEqual(usage.windows.map(\.label), ["5h"])
        XCTAssertEqual(usage.windows.first?.usedPercent, 75)
    }

    func testAgyKeepsAWindowItDoesNotKnowUnderTheLabelItGave() {
        let usage = agy(Runner(stdout: """
            {"command":{"data":{"groups":[{"name":"Claude Models","buckets":[
            {"id":"x","window":"monthly","remaining_fraction":0.5,"reset_time":"2026-12-09T00:08:39Z"}]}]}}}
            """))
        XCTAssertEqual(usage.windows.map(\.label), ["monthly"])
        XCTAssertEqual(usage.planType, "Claude Models")
    }

    func testAgyWithNoResetTimeShowsTheFigureAlone() {
        let usage = agy(Runner(stdout: """
            {"command":{"data":{"groups":[{"name":"G","buckets":[{"id":"a","window":"5h","remaining_fraction":0.5}]}]}}}
            """))
        XCTAssertNil(usage.windows.first?.resetsAt)
        XCTAssertEqual(usage.windows.first?.usedPercent, 50)
    }

    func testAgyWithNoBucketsIsAFailedRead() {
        for output in [#"{"command":{"data":{"groups":[]}}}"#,
                       #"{"command":{"data":{"groups":[{"name":"G","buckets":[]}]}}}"#,
                       #"{"command":{"data":{}}}"#,
                       #"{"response":"nothing"}"#] {
            let usage = agy(Runner(stdout: output))
            XCTAssertTrue(usage.readFailed, output)
            XCTAssertTrue(usage.windows.isEmpty, output)
            XCTAssertEqual(usage.unavailableReason, "agy usage lists no quota buckets", output)
        }
    }

    func testAgyOutputThatIsNotJsonIsAFailedRead() {
        let usage = agy(Runner(stdout: "Error: not logged in\n"))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason?.hasPrefix("agy usage is not the JSON linkC expects"), true,
                       usage.unavailableReason ?? "no reason")
    }

    func testAgyBucketWithoutAFractionNamesTheBucket() {
        let usage = agy(Runner(stdout: """
            {"command":{"data":{"groups":[{"name":"G","buckets":[{"id":"gemini-weekly","window":"weekly"}]}]}}}
            """))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "agy usage bucket gemini-weekly has no remaining_fraction")
    }

    func testAgyFractionOutsideZeroToOneIsAFailedRead() {
        for fraction in ["1.5", "-0.1"] {
            let usage = agy(Runner(stdout: """
                {"command":{"data":{"groups":[{"name":"G","buckets":[{"id":"b","window":"5h","remaining_fraction":\(fraction)}]}]}}}
                """))
            XCTAssertTrue(usage.readFailed, fraction)
            XCTAssertEqual(usage.unavailableReason, "agy usage bucket b has a remaining_fraction of \(fraction), not from 0 to 1")
        }
    }

    func testAgyResetTimeThatIsNotADateIsAFailedRead() {
        let usage = agy(Runner(stdout: """
            {"command":{"data":{"groups":[{"name":"G","buckets":[
            {"id":"b","window":"5h","remaining_fraction":0.5,"reset_time":"tomorrow"}]}]}}}
            """))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "agy usage bucket b has a reset_time that is not a date: tomorrow")
    }

    func testAgyThatExitsNonZeroIsAFailedReadWithItsOwnWords() {
        let usage = agy(Runner(stdout: "", stderr: "warning: model not recognized\nError: not logged in\n", status: 1))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "agy usage exited 1: warning: model not recognized Error: not logged in")
    }

    func testAgyThatExitsNonZeroWithNoWordsSaysOnlyTheStatus() {
        let usage = agy(Runner(stdout: "", status: 2))
        XCTAssertEqual(usage.unavailableReason, "agy usage exited 2")
        XCTAssertTrue(usage.readFailed)
    }

    func testAgyThatDoesNotAnswerInTimeIsAFailedRead() {
        let usage = agy(Runner { throw ProcessRunnerError.timedOut(seconds: 10) })
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "agy usage did not answer within 10 s")
    }

    func testAgyThatCannotBeStartedIsAFailedRead() {
        let usage = agy(Runner { throw LinkCError.process("could not start /fake/bin/agy: Permission denied") })
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "agy usage could not be run: could not start /fake/bin/agy: Permission denied")
    }

    func testAgyThatIsNotInstalledIsNotAFailureAndIsNotRun() {
        let runner = Runner(stdout: "")
        let usage = agy(runner, executable: nil)
        XCTAssertFalse(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "agy is not installed")
        XCTAssertTrue(usage.windows.isEmpty)
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testAnUnreadableReasonIsCappedSoItCannotFloodTheHover() throws {
        let usage = agy(Runner(stdout: "", stderr: String(repeating: "x", count: 3000), status: 1))
        XCTAssertEqual(try XCTUnwrap(usage.unavailableReason).count, "agy usage exited 1: ".count + 300 + 1)
        XCTAssertEqual(usage.unavailableReason?.hasSuffix("…"), true)
    }

    // MARK: - OpenCode

    private func openCode(
        _ runner: Runner, executable: String? = "/fake/bin/opencode", now: Date? = nil, calendar: Calendar = .current
    ) -> AgentUsage {
        OpenCodeUsageReader(executable: executable, run: runner.run).read(now: now ?? self.now, calendar: calendar)
    }

    private func losAngeles() throws -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        return calendar
    }

    private func utc(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text), text)
    }

    /// OpenCode counts a day from local midnight, so the count starts over at the next one.
    func testOpenCodeTodayResetsAtTheNextLocalMidnight() throws {
        let usage = openCode(Runner(stdout: #"{"steps":4}"#), now: try utc("2026-12-11T22:40:00Z"),
                             calendar: try losAngeles())
        XCTAssertEqual(usage.windows.first?.resetsAt, try utc("2026-12-12T08:00:00Z"), "00:00 PST on the 12th")
    }

    /// The day the clocks go back is 25 hours long: a day added to its start would land an hour before midnight.
    func testOpenCodeTodayResetsAtMidnightOnTheNightTheClocksGoBack() throws {
        let usage = openCode(Runner(stdout: #"{"steps":4}"#), now: try utc("2026-11-01T18:00:00Z"),
                             calendar: try losAngeles())
        XCTAssertEqual(usage.windows.first?.resetsAt, try utc("2026-11-02T08:00:00Z"), "00:00 PST on the 2nd")
    }

    /// A read made at midnight sharp counts the new day, which ends a day later, never at that same midnight.
    func testOpenCodeTodayReadAtMidnightResetsAtTheNextOne() throws {
        let usage = openCode(Runner(stdout: #"{"steps":0}"#), now: try utc("2026-12-12T08:00:00Z"),
                             calendar: try losAngeles())
        XCTAssertEqual(usage.windows.first?.resetsAt, try utc("2026-12-13T08:00:00Z"))
    }

    func testOpenCodeCountsTodaysRequestsAsItsSteps() throws {
        let usage = openCode(Runner(stdout: try fixture("usage-opencode-stats")))
        XCTAssertFalse(usage.readFailed)
        XCTAssertNil(usage.unavailableReason)
        XCTAssertEqual(usage.agent, .opencode)
        XCTAssertEqual(usage.observedAt, now)
        XCTAssertEqual(usage.planType, "1000 requests/day, assumed: OpenCode publishes no quota")
        XCTAssertEqual(usage.windows.count, 1)
        XCTAssertEqual(usage.windows.first?.label, "day")
        XCTAssertEqual(usage.windows.first?.requests, 4, "steps, not prompts: one prompt can send several requests")
        XCTAssertEqual(usage.windows.first?.requestLimit, 1000)
        XCTAssertEqual(try XCTUnwrap(usage.windows.first?.usedPercent), 0.4, accuracy: 1e-9, "4 of 1000")
    }

    func testOpenCodeIsRunAsStatsForTodayWithoutSelfUpdating() throws {
        let runner = Runner(stdout: try fixture("usage-opencode-stats"))
        _ = openCode(runner)
        XCTAssertEqual(runner.calls.first?.executable, "/fake/bin/opencode")
        XCTAssertEqual(runner.calls.first?.arguments, ["stats", "--days", "1", "--json"])
        XCTAssertEqual(runner.calls.first?.timeout, 10)
        XCTAssertEqual(runner.calls.first?.environment[AgentDescriptor.openCodeAutoUpdateKey], "1",
                       "a poll every five minutes must not start OpenCode's own update")
    }

    func testOpenCodeWithNoRequestsTodayIsZero() {
        let usage = openCode(Runner(stdout: #"{"sessions":0,"prompts":0,"steps":0}"#))
        XCTAssertEqual(usage.windows.first?.requests, 0)
        XCTAssertFalse(usage.readFailed)
    }

    func testOpenCodeStatsWithNoStepsCountIsAFailedRead() {
        let usage = openCode(Runner(stdout: #"{"sessions":1,"prompts":1}"#))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "opencode stats has no steps count")
    }

    func testOpenCodeStepsThatAreNegativeAreAFailedRead() {
        let usage = openCode(Runner(stdout: #"{"steps":-3}"#))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "opencode stats has a steps count of -3")
    }

    func testOpenCodeOutputThatIsNotJsonIsAFailedRead() {
        let usage = openCode(Runner(stdout: "no sessions yet"))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason?.hasPrefix("opencode stats is not the JSON linkC expects"), true,
                       usage.unavailableReason ?? "no reason")
    }

    func testOpenCodeThatExitsNonZeroIsAFailedRead() {
        let usage = openCode(Runner(stdout: "", stderr: "database is locked", status: 1))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "opencode stats exited 1: database is locked")
    }

    func testOpenCodeThatDoesNotAnswerInTimeIsAFailedRead() {
        let usage = openCode(Runner { throw ProcessRunnerError.timedOut(seconds: 10) })
        XCTAssertEqual(usage.unavailableReason, "opencode stats did not answer within 10 s")
        XCTAssertTrue(usage.readFailed)
    }

    func testOpenCodeThatIsNotInstalledIsNotAFailureAndIsNotRun() {
        let runner = Runner(stdout: "")
        let usage = openCode(runner, executable: nil)
        XCTAssertFalse(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "opencode is not installed")
        XCTAssertTrue(runner.calls.isEmpty)
    }
}
