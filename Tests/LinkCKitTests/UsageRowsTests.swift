import XCTest
@testable import LinkCKit

final class UsageRowsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private let hour: TimeInterval = 3600
    private let day: TimeInterval = 86_400

    private func window(_ label: String, _ percent: Double?, resetsIn: TimeInterval?) -> UsageWindow {
        UsageWindow(label: label, usedPercent: percent, tokens: nil, resetsAt: resetsIn.map { now.addingTimeInterval($0) })
    }

    /// A reading as either provider reports it.
    private func reading(
        _ windows: [UsageWindow], agent: AgentKind = .codex, observedAgo: TimeInterval = 120, plan: String? = "pro"
    ) -> AgentUsage {
        AgentUsage(agent: agent, windows: windows, planType: plan,
                   observedAt: now.addingTimeInterval(-observedAgo), unavailableReason: nil)
    }

    private func cap(_ agent: AgentKind, clearsIn: TimeInterval, reason: String = "usage cap") -> AgentLimitStatus {
        AgentLimitStatus(
            agent: agent, reason: reason, limitedAt: now.addingTimeInterval(-60),
            cooldownExpiresAt: now.addingTimeInterval(clearsIn))
    }

    private func build(
        claude: AgentUsage? = nil, codex: AgentUsage? = nil, agy: AgentUsage? = nil, dsh: AgentUsage? = nil,
        opencode: AgentUsage? = nil, limits: [AgentKind: AgentLimitStatus] = [:],
        isEnabled: (AgentKind) -> Bool = { _ in true }
    ) -> [UsageRow] {
        UsageRows.build(claude: claude, codex: codex, agy: agy, dsh: dsh, opencode: opencode, limits: limits,
                        isEnabled: isEnabled, now: now)
    }

    private func lines(_ rows: [UsageRow], _ agent: AgentKind) -> [UsageLine] {
        rows.first { $0.agent == agent }?.lines ?? []
    }

    func testTheRowOrderIsFixed() {
        let result = build(
            claude: reading([window("5h", 37, resetsIn: hour)], agent: .claude, plan: nil),
            codex: reading([window("5h", 68, resetsIn: hour)]),
            limits: [.cursor: cap(.cursor, clearsIn: 10_800), .grok: cap(.grok, clearsIn: 3600),
                     .opencode: cap(.opencode, clearsIn: 1800), .kilo: cap(.kilo, clearsIn: 900),
                     .freebuff: cap(.freebuff, clearsIn: 1200),
                     .crush: cap(.crush, clearsIn: 1200),
                     .agy: cap(.agy, clearsIn: 600)])
        XCTAssertEqual(result.map(\.agent), [.claude, .codex, .cursor, .grok, .opencode, .freebuff, .kilo, .crush, .agy])
        XCTAssertTrue(result.allSatisfy { !$0.lines.isEmpty })
    }

    // MARK: - A reading: one line per window

    func testAFreshReadingGivesAMeterPerWindow() {
        let result = build(codex: reading([window("5h", 12, resetsIn: 2 * hour), window("7d", 91, resetsIn: 2 * day)]))
        let codex = lines(result, .codex)
        XCTAssertEqual(codex.map(\.window), ["5h", "wk"])
        XCTAssertEqual(codex.map(\.text), ["12% · 2h", "91% · 2d"])
        XCTAssertEqual(codex.map(\.percent), [12, 91])
        XCTAssertEqual(codex.map(\.tone), [nil, .working])
        XCTAssertEqual(codex.map(\.isStale), [false, false])
        XCTAssertEqual(codex.map(\.help), ["pro · read 2m ago", "pro · read 2m ago"])
    }

    func testClaudesRowTakesTheSameShape() {
        let result = build(claude: reading([window("5h", 0, resetsIn: 5 * hour), window("7d", 29, resetsIn: 4 * day)],
                                           agent: .claude, plan: nil))
        XCTAssertEqual(lines(result, .claude).map(\.window), ["5h", "wk"])
        XCTAssertEqual(lines(result, .claude).map(\.text), ["0% · 5h", "29% · 4d"])
        XCTAssertEqual(lines(result, .claude).map(\.help), ["read 2m ago", "read 2m ago"])
    }

    func testAWindowThatHasResetReadsZeroAndReset() {
        // The Codex case: the newest record is days old and both its windows have rolled over since.
        let result = build(codex: reading(
            [window("5h", 12, resetsIn: -2 * hour), window("7d", 91, resetsIn: -1800)], observedAgo: 3 * day))
        let codex = lines(result, .codex)
        XCTAssertEqual(codex.map(\.window), ["5h", "wk"])
        XCTAssertEqual(codex.map(\.text), ["0% · reset", "0% · reset"])
        XCTAssertEqual(codex.map(\.percent), [0, 0])
        XCTAssertEqual(codex.map(\.tone), [nil, nil])
        XCTAssertEqual(codex.map(\.isStale), [false, false], "a rolled window is a fact, not a stale reading")
        XCTAssertEqual(codex.map(\.help),
                       ["window reset 2h ago; nothing read since", "window reset 30m ago; nothing read since"])
    }

    /// The help of a window that rolled over days ago reads in days, as a wait does: never "72h".
    func testAWindowThatResetDaysAgoSaysSoInDays() {
        func help(_ resetsIn: TimeInterval) -> String? {
            lines(build(codex: reading([window("7d", 91, resetsIn: resetsIn)])), .codex).first?.help
        }
        XCTAssertEqual(help(-(day - 1)), "window reset 23h ago; nothing read since")
        XCTAssertEqual(help(-3 * day), "window reset 3d ago; nothing read since")
        XCTAssertEqual(help(-9 * day), "window reset 1w 2d ago; nothing read since")
    }

    func testAWindowResettingRightNowHasReset() {
        let result = build(codex: reading([window("5h", 40, resetsIn: 0)]))
        XCTAssertEqual(lines(result, .codex).map(\.text), ["0% · reset"])
    }

    func testOneRolledWindowDoesNotRollTheOther() {
        let result = build(codex: reading([window("5h", 12, resetsIn: -60), window("7d", 91, resetsIn: 2 * day)]))
        XCTAssertEqual(lines(result, .codex).map(\.text), ["0% · reset", "91% · 2d"])
        XCTAssertEqual(lines(result, .codex).map(\.tone), [nil, .working])
    }

    func testAnOldReadingDimsItsLiveWindowsAndSilencesTheAmber() {
        let result = build(codex: reading([window("5h", 85, resetsIn: 2 * hour)], observedAgo: AgentUsage.staleAfter + 60))
        XCTAssertEqual(lines(result, .codex).map(\.isStale), [true])
        XCTAssertEqual(lines(result, .codex).map(\.tone), [nil])
        XCTAssertEqual(lines(result, .codex).map(\.text), ["85% · 2h"])
        XCTAssertEqual(lines(result, .codex).map(\.help), ["pro · read 1h ago"])
    }

    func testAReadingAtTheStaleLimitIsStillFresh() {
        let result = build(codex: reading([window("5h", 85, resetsIn: hour)], observedAgo: AgentUsage.staleAfter))
        XCTAssertEqual(lines(result, .codex).map(\.isStale), [false])
        XCTAssertEqual(lines(result, .codex).map(\.tone), [.working])
    }

    func testTheAmberThresholdStartsAtEightyOnTheRoundedFigure() {
        func tone(_ percent: Double) -> TUITone? {
            lines(build(codex: reading([window("5h", percent, resetsIn: hour)])), .codex).first?.tone
        }
        XCTAssertNil(tone(79.4))
        XCTAssertEqual(tone(80), .working)
        XCTAssertEqual(tone(79.6), .working, "79.6 rounds to 80, the same figure the text prints")
        XCTAssertEqual(lines(build(codex: reading([window("5h", 79.6, resetsIn: hour)])), .codex).first?.text, "80% · 1h")
        XCTAssertEqual(tone(100), .working)
    }

    func testTheFigureIsRoundedOnce() {
        let result = build(codex: reading([window("5h", 37.4, resetsIn: nil)]))
        XCTAssertEqual(lines(result, .codex).first?.percent, 37)
        XCTAssertEqual(lines(result, .codex).first?.text, "37%")
    }

    func testAReadingWithOnlyAWeeklyWindowIsOneWeeklyLine() {
        let result = build(codex: reading([window("7d", 55, resetsIn: 3 * day)]))
        XCTAssertEqual(lines(result, .codex).map(\.window), ["wk"])
        XCTAssertEqual(lines(result, .codex).map(\.text), ["55% · 3d"])
    }

    func testAWindowWithNoPercentageHasNoLine() {
        let result = build(codex: reading([window("5h", nil, resetsIn: hour), window("7d", 55, resetsIn: day)]))
        XCTAssertEqual(lines(result, .codex).map(\.window), ["wk"])
    }

    func testAReadingWhoseWindowsCarryNoPercentageHasNoRow() {
        let result = build(codex: reading([window("5h", nil, resetsIn: hour)]))
        XCTAssertTrue(result.isEmpty)
    }

    func testWindowsAreOrderedFiveHourThenWeeklyThenTheRestAsRead() {
        let result = build(codex: reading([
            window("60m", 5, resetsIn: hour), window("7d", 20, resetsIn: day), window("30m", 6, resetsIn: hour),
            window("5h", 10, resetsIn: hour),
        ]))
        XCTAssertEqual(lines(result, .codex).map(\.window), ["5h", "wk", "60m", "30m"])
    }

    func testAWindowWithNoResetTimeShowsTheFigureAlone() {
        XCTAssertEqual(lines(build(codex: reading([window("5h", 68, resetsIn: nil)])), .codex).map(\.text), ["68%"])
    }

    func testAWaitReadsInMinutesAndHoursUnderADayThenInDays() {
        func text(_ resetsIn: TimeInterval) -> String? {
            lines(build(codex: reading([window("7d", 10, resetsIn: resetsIn)])), .codex).first?.text
        }
        XCTAssertEqual(text(1800), "10% · 30m")
        XCTAssertEqual(text(5400), "10% · 1h")
        XCTAssertEqual(text(day - 1), "10% · 23h", "a weekly reset never reads 24h")
        XCTAssertEqual(text(day), "10% · 1d")
        XCTAssertEqual(text(9 * day), "10% · 1w 2d")
    }

    func testAPlanAndAReadingAgeBothGoInTheHelpWhenKnown() {
        let withPlan = build(codex: reading([window("5h", 10, resetsIn: hour)], plan: "plus"))
        XCTAssertEqual(lines(withPlan, .codex).first?.help, "plus · read 2m ago")
        let noPlan = build(codex: reading([window("5h", 10, resetsIn: hour)], plan: nil))
        XCTAssertEqual(lines(noPlan, .codex).first?.help, "read 2m ago")
        let emptyPlan = build(codex: reading([window("5h", 10, resetsIn: hour)], plan: ""))
        XCTAssertEqual(lines(emptyPlan, .codex).first?.help, "read 2m ago")
    }

    /// The age of a reading that is days old reads in days too.
    func testTheAgeOfAReadingDaysOldReadsInDays() {
        let result = build(codex: reading([window("7d", 10, resetsIn: day)], observedAgo: 3 * day))
        XCTAssertEqual(lines(result, .codex).map(\.help), ["pro · read 3d ago"])
    }

    /// A reading with no time cannot be shown to be current: it is stale, so it dims and is never
    /// amber, and its help has no age to give.
    func testAReadingWithNoTimeHasNoAgeAndIsStale() {
        let untimed = AgentUsage(agent: .claude, windows: [window("5h", 90, resetsIn: hour)], planType: nil,
                                 observedAt: nil, unavailableReason: nil)
        let line = lines(build(claude: untimed), .claude).first
        XCTAssertEqual(line?.text, "90% · 1h")
        XCTAssertEqual(line?.help, "")
        XCTAssertEqual(line?.isStale, true)
        XCTAssertNil(line?.tone, "a stale line is never amber")
    }

    // MARK: - Nothing to show means no row

    func testAgentsThatReportNothingHaveNoRow() {
        let result = build(codex: .unavailable(.codex, reason: "no session records found"))
        XCTAssertTrue(result.isEmpty)
        XCTAssertTrue(build().isEmpty, "no reading yet is no row")
    }

    func testAnAgentWithNoSourceAndNoCapHasNoRow() {
        let result = build(codex: .unavailable(.codex, reason: "no ~/.codex/sessions directory"))
        for agent in [AgentKind.cursor, .opencode, .freebuff, .agy, .grok, .kilo, .crush] {
            XCTAssertTrue(lines(result, agent).isEmpty, "\(agent)")
        }
        XCTAssertTrue(result.isEmpty)
    }

    func testAnExpiredCapIsNoRow() {
        let expired = AgentLimitStatus(
            agent: .cursor, reason: "usage cap", limitedAt: now.addingTimeInterval(-7200),
            cooldownExpiresAt: now.addingTimeInterval(-60))
        XCTAssertTrue(build(limits: [.cursor: expired]).isEmpty)
    }

    func testAnExpiredCapLeavesTheWindowsShowing() {
        let expired = AgentLimitStatus(
            agent: .codex, reason: "usage cap", limitedAt: now.addingTimeInterval(-7200),
            cooldownExpiresAt: now.addingTimeInterval(-60))
        let result = build(codex: reading([window("5h", 12, resetsIn: hour)]), limits: [.codex: expired])
        XCTAssertEqual(lines(result, .codex).map(\.text), ["12% · 1h"])
    }

    func testADisabledAgentHasNoRow() {
        let result = build(
            claude: reading([window("5h", 10, resetsIn: hour)], agent: .claude),
            codex: reading([window("5h", 20, resetsIn: hour)]),
            limits: [.cursor: cap(.cursor, clearsIn: 900), .agy: cap(.agy, clearsIn: 900)],
            isEnabled: { ![.codex, .cursor].contains($0) })
        XCTAssertEqual(result.map(\.agent), [.claude, .agy])
    }

    // MARK: - agy, dsh and OpenCode

    /// What the dsh reader reports: one daily window, with the requests it counted against its limit.
    private func dshReading(used: Int = 32, limit: Int = 1000, resetsIn: TimeInterval? = 13 * 3600,
                            observedAgo: TimeInterval = 120) -> AgentUsage {
        AgentUsage(
            agent: .dsh,
            windows: [UsageWindow(label: "day", usedPercent: Double(used) / Double(limit) * 100, tokens: nil,
                                  resetsAt: resetsIn.map { now.addingTimeInterval($0) },
                                  requests: used, requestLimit: limit)],
            planType: "\(limit) free requests/day", observedAt: now.addingTimeInterval(-observedAgo),
            unavailableReason: nil)
    }

    /// What the OpenCode reader reports: a count of today's requests and nothing to measure it against.
    private func openCodeReading(requests: Int, observedAgo: TimeInterval = 120, resetsIn: TimeInterval? = nil) -> AgentUsage {
        AgentUsage(
            agent: .opencode,
            windows: [UsageWindow(label: "today", usedPercent: nil, tokens: nil,
                                  resetsAt: resetsIn.map { now.addingTimeInterval($0) }, requests: requests)],
            planType: "OpenCode publishes no quota", observedAt: now.addingTimeInterval(-observedAgo),
            unavailableReason: nil)
    }

    func testAgyReadingGivesTheSameMetersAsCodex() {
        let result = build(agy: reading(
            [window("5h", 0, resetsIn: 5 * hour), window("7d", 6, resetsIn: 5 * day)], agent: .agy, plan: "Gemini Models"))
        let agy = lines(result, .agy)
        XCTAssertEqual(agy.map(\.window), ["5h", "wk"])
        XCTAssertEqual(agy.map(\.text), ["0% · 5h", "6% · 5d"])
        XCTAssertEqual(agy.map(\.percent), [0, 6])
        XCTAssertEqual(agy.map(\.help), ["Gemini Models · read 2m ago", "Gemini Models · read 2m ago"])
    }

    /// Two groups each have a 5h and a weekly window: each is tagged with its group's first word, in the order the
    /// groups were read, and its hover names its own group.
    func testAgyWithTwoGroupsTagsEachWindowWithItsGroup() {
        let windows = [
            UsageWindow(label: "7d", usedPercent: 10, tokens: nil, resetsAt: now + 5 * day, group: "Gemini Models"),
            UsageWindow(label: "5h", usedPercent: 0, tokens: nil, resetsAt: now + 5 * hour, group: "Gemini Models"),
            UsageWindow(label: "7d", usedPercent: 50, tokens: nil, resetsAt: now + 4 * day, group: "Claude Models"),
            UsageWindow(label: "5h", usedPercent: 25, tokens: nil, resetsAt: now + 2 * hour, group: "Claude Models")]
        let agy = lines(build(agy: reading(windows, agent: .agy, plan: "Gemini Models, Claude Models")), .agy)
        XCTAssertEqual(agy.map(\.window), ["gemini 5h", "gemini wk", "claude 5h", "claude wk"])
        XCTAssertEqual(agy.map(\.text), ["0% · 5h", "10% · 5d", "25% · 2h", "50% · 4d"])
        XCTAssertEqual(agy.map(\.help), ["Gemini Models · read 2m ago", "Gemini Models · read 2m ago",
                                         "Claude Models · read 2m ago", "Claude Models · read 2m ago"])
    }

    func testAWindowGroupsTagIsItsFirstWordInLowerCaseCutToSixCharacters() {
        XCTAssertEqual(UsageRows.groupTag("Gemini Models"), "gemini")
        XCTAssertEqual(UsageRows.groupTag("Claude Models"), "claude")
        XCTAssertEqual(UsageRows.groupTag("GPT"), "gpt")
        XCTAssertEqual(UsageRows.groupTag("Anthropic Models"), "anthro")
        XCTAssertEqual(UsageRows.groupTag("  Open Source"), "open")
    }

    func testAgyWithOneGroupKeepsTheBareWindowLabels() {
        let agy = lines(build(agy: reading(
            [window("5h", 0, resetsIn: 5 * hour), window("7d", 6, resetsIn: 5 * day)], agent: .agy, plan: "Gemini Models")), .agy)
        XCTAssertEqual(agy.map(\.window), ["5h", "wk"])
    }

    func testDshReadingIsADayMeterWithItsCountInTheHelp() {
        let dsh = lines(build(dsh: dshReading()), .dsh)
        XCTAssertEqual(dsh.map(\.window), ["day"])
        XCTAssertEqual(dsh.map(\.percent), [3])
        XCTAssertEqual(dsh.map(\.text), ["3% · 13h"])
        XCTAssertEqual(dsh.map(\.help), ["1000 free requests/day · 32/1000 used · read 2m ago"])
    }

    func testDshAtItsLimitIsAmber() {
        XCTAssertEqual(lines(build(dsh: dshReading(used: 900)), .dsh).map(\.tone), [.working])
    }

    /// A day that has rolled over reads empty, and the count it carried is not repeated: it no longer holds.
    func testADshDayThatHasResetReadsZeroAndReset() {
        let line = lines(build(dsh: dshReading(resetsIn: -3600)), .dsh).first
        XCTAssertEqual(line?.text, "0% · reset")
        XCTAssertEqual(line?.help, "window reset 1h ago; nothing read since")
    }

    func testOpenCodeIsOneInfoLineWithNoMeter() {
        let line = lines(build(opencode: openCodeReading(requests: 3)), .opencode)
        XCTAssertEqual(line.count, 1)
        XCTAssertEqual(line.first?.text, "today 3 requests")
        XCTAssertNil(line.first?.window)
        XCTAssertNil(line.first?.percent, "no limit is published, so there is no bar to draw")
        XCTAssertNil(line.first?.tone)
        XCTAssertEqual(line.first?.isStale, false)
        XCTAssertEqual(line.first?.help, "OpenCode publishes no quota · read 2m ago")
    }

    func testOpenCodeSaysOneRequestInTheSingular() {
        XCTAssertEqual(lines(build(opencode: openCodeReading(requests: 1)), .opencode).map(\.text), ["today 1 request"])
        XCTAssertEqual(lines(build(opencode: openCodeReading(requests: 0)), .opencode).map(\.text), ["today 0 requests"])
    }

    /// The count is of a day that ends at local midnight: once that has passed it is nobody's count of today, and
    /// nothing is shown until the next poll reads the new day.
    func testOpenCodesCountIsDroppedOnceItsDayHasEnded() {
        XCTAssertEqual(lines(build(opencode: openCodeReading(requests: 3, resetsIn: 3600)), .opencode).map(\.text),
                       ["today 3 requests"])
        for ended in [-1.0, 0, -3600] {
            let result = build(opencode: openCodeReading(requests: 3, resetsIn: ended))
            XCTAssertTrue(result.isEmpty, "a day that ended \(ended) s from now leaves no row")
        }
    }

    func testAnOldOpenCodeCountDims() {
        let result = build(opencode: openCodeReading(requests: 3, observedAgo: AgentUsage.staleAfter + 60))
        XCTAssertEqual(lines(result, .opencode).map(\.isStale), [true])
    }

    func testTheNewAgentsKeepTheirPlaceInTheOrder() {
        let result = build(
            claude: reading([window("5h", 1, resetsIn: hour)], agent: .claude),
            codex: reading([window("5h", 2, resetsIn: hour)]),
            agy: reading([window("5h", 3, resetsIn: hour)], agent: .agy),
            dsh: dshReading(), opencode: openCodeReading(requests: 4))
        XCTAssertEqual(result.map(\.agent), [.claude, .codex, .opencode, .dsh, .agy])
    }

    /// A cap linkC watched outranks a reading for every agent, the new ones included.
    func testACapOutranksTheNewAgentsReadings() {
        let result = build(
            agy: reading([window("5h", 3, resetsIn: hour)], agent: .agy),
            dsh: dshReading(), opencode: openCodeReading(requests: 4),
            limits: [.agy: cap(.agy, clearsIn: 900), .dsh: cap(.dsh, clearsIn: 900), .opencode: cap(.opencode, clearsIn: 900)])
        for agent in [AgentKind.agy, .dsh, .opencode] {
            XCTAssertEqual(lines(result, agent).map(\.text), ["⊘ limit · retry 15m"], "\(agent)")
        }
    }

    func testADisabledNewAgentHasNoRow() {
        let result = build(
            agy: reading([window("5h", 3, resetsIn: hour)], agent: .agy),
            dsh: dshReading(), opencode: openCodeReading(requests: 4),
            isEnabled: { ![.agy, .opencode].contains($0) })
        XCTAssertEqual(result.map(\.agent), [.dsh])
    }

    func testAFailedReadOfANewAgentIsAnError() {
        for agent in [AgentKind.agy, .dsh, .opencode] {
            let failed = AgentUsage.unavailable(agent, reason: "exited 1: not logged in", failed: true)
            let result = build(agy: agent == .agy ? failed : nil, dsh: agent == .dsh ? failed : nil,
                               opencode: agent == .opencode ? failed : nil)
            XCTAssertEqual(lines(result, agent).map(\.text), ["× can't read usage"], "\(agent)")
            XCTAssertEqual(lines(result, agent).map(\.help), ["exited 1: not logged in"], "\(agent)")
            XCTAssertEqual(lines(result, agent).map(\.tone), [.error], "\(agent)")
        }
    }

    func testANewAgentThatIsNotSetUpHasNoRow() {
        let result = build(agy: .unavailable(.agy, reason: "agy is not installed"),
                           dsh: .unavailable(.dsh, reason: "no OPENROUTER_API_KEY in ~/.dsh/.env"),
                           opencode: .unavailable(.opencode, reason: "opencode is not installed"))
        XCTAssertTrue(result.isEmpty)
    }

    // MARK: - A cap outranks everything

    func testACapOutranksTheWindows() {
        let result = build(codex: reading([window("5h", 12, resetsIn: hour), window("7d", 91, resetsIn: day)]),
                           limits: [.codex: cap(.codex, clearsIn: 2 * hour)])
        let codex = lines(result, .codex)
        XCTAssertEqual(codex.count, 1)
        XCTAssertEqual(codex.first?.text, "⊘ limit · retry 2h")
        XCTAssertNil(codex.first?.window)
        XCTAssertNil(codex.first?.percent)
        XCTAssertEqual(codex.first?.tone, .working)
        XCTAssertEqual(codex.first?.isStale, false)
        XCTAssertEqual(codex.first?.help,
                       "usage cap · seen 1m ago · retry is linkC's own wait, not the provider's reset")
    }

    /// A retry that is days away reads in days, as a wait does: never "72h".
    func testACapThatClearsInDaysReadsInDays() {
        func text(_ clearsIn: TimeInterval) -> String? {
            lines(build(limits: [.cursor: cap(.cursor, clearsIn: clearsIn)]), .cursor).first?.text
        }
        XCTAssertEqual(text(day - 1), "⊘ limit · retry 23h")
        XCTAssertEqual(text(3 * day), "⊘ limit · retry 3d")
    }

    /// How long ago a cap was seen reads in days too.
    func testACapSeenDaysAgoSaysSoInDays() {
        let old = AgentLimitStatus(
            agent: .cursor, reason: "usage cap", limitedAt: now.addingTimeInterval(-3 * day),
            cooldownExpiresAt: now.addingTimeInterval(day))
        XCTAssertEqual(lines(build(limits: [.cursor: old]), .cursor).first?.help,
                       "usage cap · seen 3d ago · retry is linkC's own wait, not the provider's reset")
    }

    func testACapOnAnAgentWithNoSourceIsItsOnlyLine() {
        let result = build(limits: [.cursor: cap(.cursor, clearsIn: 900)])
        XCTAssertEqual(lines(result, .cursor).map(\.text), ["⊘ limit · retry 15m"])
    }

    /// agy limits one quota pool at a time: its hover says which, and a limit with no pool reads as before.
    func testAnAgyCapNamesItsPoolInItsHelp() {
        let gemini = AgentLimitStatus(
            agent: .agy, reason: "quota exceeded", limitedAt: now.addingTimeInterval(-60),
            cooldownExpiresAt: now.addingTimeInterval(900), pool: "gemini")
        let line = lines(build(limits: [.agy: gemini]), .agy).first
        XCTAssertEqual(line?.text, "⊘ limit · retry 15m")
        XCTAssertEqual(line?.help.hasPrefix("Gemini pool: quota exceeded"), true)
        XCTAssertEqual(lines(build(limits: [.agy: cap(.agy, clearsIn: 900)]), .agy).first?.help.hasPrefix("usage cap"), true)
    }

    func testACapOutranksAFailedRead() {
        let failed = AgentUsage.unavailable(.codex, reason: "rate-limit record could not be read", failed: true)
        let result = build(codex: failed, limits: [.codex: cap(.codex, clearsIn: 900)])
        XCTAssertEqual(lines(result, .codex).map(\.text), ["⊘ limit · retry 15m"])
    }

    // MARK: - A failed read reaches the screen

    func testAFailedReadWithNoReasonSaysSo() {
        let failed = AgentUsage(agent: .codex, windows: [], planType: nil, observedAt: nil,
                                unavailableReason: nil, readFailed: true)
        XCTAssertEqual(lines(build(codex: failed), .codex).map(\.help), ["no reason given"])
    }

    func testAFailedReadIsAnError() {
        let failed = AgentUsage.unavailable(.codex, reason: "rate-limit record could not be read", failed: true)
        let codex = lines(build(codex: failed), .codex)
        XCTAssertEqual(codex.count, 1)
        XCTAssertEqual(codex.first?.text, "× can't read usage")
        XCTAssertEqual(codex.first?.tone, .error)
        XCTAssertEqual(codex.first?.help, "rate-limit record could not be read")
        XCTAssertNil(codex.first?.window)
        XCTAssertNil(codex.first?.percent)
        XCTAssertEqual(codex.first?.isStale, false)
    }
}
