import XCTest
@testable import LinkCKit

/// A plain terminal the user started an agent in turns into that agent: Claude's own status file says
/// whether it works, idles or waits on you, and the tree, the tabs, the project dot and the attention
/// list read it like a session's.
final class TerminalAgentActivityTests: XCTestCase {
    private var directory: URL!
    private var logged: [String] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-sessions-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        logged = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// Process 500 is the shell; 501 runs under it, 502 under 501. 900 belongs to another terminal.
    private let parents: [pid_t: pid_t] = [501: 500, 502: 501, 900: 1]

    /// When each process started, as the kernel says.
    private let started: [pid_t: Date] = [501: Date(timeIntervalSince1970: 1_789_000_000)]

    private func reader() -> ClaudeActivityReader {
        ClaudeActivityReader(directory: directory, parentPid: { [parents] in parents[$0] },
                             startTime: { [started] in started[$0] },
                             log: { [weak self] in self?.logged.append($0) })
    }

    /// `procStart` as Claude writes it for `date`, in UTC.
    private func procStart(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        let text = formatter.string(from: date)
        // `ps -o lstart` pads a one-digit day with a space: "Thu Dec  3".
        let parts = text.split(separator: " ")
        return parts[2].count == 1 ? "\(parts[0]) \(parts[1])  \(parts[2...].joined(separator: " "))" : text
    }

    private func write(pid: pid_t, _ fields: [String: Any]) throws {
        var body = fields
        if body["pid"] == nil { body["pid"] = Int(pid) }
        let data = try JSONSerialization.data(withJSONObject: body)
        try data.write(to: directory.appendingPathComponent("\(pid).json"))
    }

    func testABusyClaudeUnderTheShellWorks() throws {
        try write(pid: 501, ["status": "busy", "statusUpdatedAt": 1_790_000_000_000])
        let activity = reader().activity(underShell: 500)
        XCTAssertEqual(activity?.state, .working)
        XCTAssertEqual(activity?.since, Date(timeIntervalSince1970: 1_790_000_000))
    }

    func testAWaitingClaudeSaysWhatItWaitsFor() throws {
        try write(pid: 502, ["status": "waiting", "waitingFor": "approve Bash", "statusUpdatedAt": 1_790_000_000_000])
        let activity = reader().activity(underShell: 500)
        XCTAssertEqual(activity?.state, .waiting)
        XCTAssertEqual(activity?.waitingFor, "approve Bash")
    }

    func testAnIdleClaudeIdles() throws {
        try write(pid: 501, ["status": "idle", "statusUpdatedAt": 1_790_000_000_000])
        XCTAssertEqual(reader().activity(underShell: 500)?.state, .idle)
    }

    /// linkC starts Claude itself, so the process it started is the one that reports; behind a wrapper script,
    /// it is one under it.
    func testALaunchedClaudeIsReadByItsOwnProcessOrOneUnderIt() throws {
        XCTAssertNil(reader().activity(ofLaunched: 501))
        try write(pid: 502, ["status": "waiting", "waitingFor": "permission prompt", "statusUpdatedAt": 1_790_000_000_000])
        XCTAssertEqual(reader().activity(ofLaunched: 501)?.state, .waiting)
        try write(pid: 501, ["status": "busy", "statusUpdatedAt": 1_790_000_000_000])
        XCTAssertEqual(reader().activity(ofLaunched: 501)?.state, .working)
        XCTAssertEqual(logged, [])
    }

    func testAClaudeInAnotherTerminalIsNotThisOne() throws {
        try write(pid: 900, ["status": "busy", "statusUpdatedAt": 1_790_000_000_000])
        XCTAssertNil(reader().activity(underShell: 500))
    }

    func testAFileWhosePidDisagreesWithItsNameIsIgnored() throws {
        try write(pid: 501, ["pid": 777, "status": "busy", "statusUpdatedAt": 1_790_000_000_000])
        XCTAssertNil(reader().activity(underShell: 500))
    }

    func testTheMostRecentlyUpdatedClaudeWins() throws {
        try write(pid: 501, ["status": "busy", "statusUpdatedAt": 1_790_000_000_000])
        try write(pid: 502, ["status": "busy", "statusUpdatedAt": 1_790_000_005_000])
        XCTAssertEqual(reader().activity(underShell: 500)?.since, Date(timeIntervalSince1970: 1_790_000_005))
    }

    func testAWaitingClaudeIsNotHiddenByANewerBusyOne() throws {
        try write(pid: 501, ["status": "waiting", "statusUpdatedAt": 1_790_000_000_000])
        try write(pid: 502, ["status": "busy", "statusUpdatedAt": 1_790_000_005_000])
        XCTAssertEqual(reader().activity(underShell: 500)?.state, .waiting)
    }

    func testAFileLeftByADeadClaudeWhosePidWasReusedIsIgnoredAndLogged() throws {
        try write(pid: 501, ["status": "busy", "statusUpdatedAt": 1_790_000_000_000,
                             "procStart": procStart(Date(timeIntervalSince1970: 1_788_000_000))])
        XCTAssertNil(reader().activity(underShell: 500))
        XCTAssertEqual(logged.count, 1)
    }

    /// Claude writes its start in UTC whatever the machine's zone: this is a real file's value, for a process `ps`
    /// shows as started Mon Nov 30 18:35:09 2026 in US Central time.
    func testProcStartIsReadAsUTC() {
        XCTAssertEqual(ClaudeActivityReader.parseProcStart("Tue Dec  1 00:35:09 2026"),
                       Date(timeIntervalSince1970: 1_796_085_309))
    }

    func testAFileWhoseStartMatchesTheRunningProcessIsRead() throws {
        try write(pid: 501, ["status": "busy", "statusUpdatedAt": 1_790_000_000_000,
                             "procStart": procStart(Date(timeIntervalSince1970: 1_789_000_000))])
        XCTAssertEqual(reader().activity(underShell: 500)?.state, .working)
    }

    func testAFileWithNoUpdateTimeIsLoggedAndReadsAsNoStatus() throws {
        try write(pid: 501, ["status": "busy"])
        XCTAssertNil(reader().activity(underShell: 500))
        XCTAssertEqual(logged.count, 1)
    }

    func testAnUnknownStatusIsLoggedOnceAndReadsAsNoStatus() throws {
        try write(pid: 501, ["status": "pondering", "statusUpdatedAt": 1_790_000_000_000])
        let reader = reader()
        XCTAssertNil(reader.activity(underShell: 500))
        XCTAssertNil(reader.activity(underShell: 500))
        XCTAssertEqual(logged.count, 1)
        XCTAssertTrue(logged[0].contains("pondering"))
    }

    func testAMissingFolderReadsAsNoStatusWithoutALog() {
        var lines: [String] = []
        let gone = ClaudeActivityReader(directory: directory.appendingPathComponent("nope"),
                                        parentPid: { _ in nil }, log: { lines.append($0) })
        XCTAssertNil(gone.activity(underShell: 500))
        XCTAssertEqual(lines, [], "Claude not having run yet is no failure")
    }

    // MARK: - How a converted terminal reads

    private let since = Date(timeIntervalSince1970: 1_790_000_000)

    private func activity(_ state: TerminalAgentActivity.State, waitingFor: String? = nil) -> TerminalAgentActivity {
        TerminalAgentActivity(state: state, waitingFor: waitingFor, since: since)
    }

    private func row(id: String = "t1", cwd: String = "/p", agent: AgentKind?, activity: TerminalAgentActivity? = nil) -> ShellRow {
        ShellRow(id: id, cwd: cwd, title: "p", state: .running, detectedAgent: agent, agentActivity: activity)
    }

    func testTheGlyphFollowsTheAgent() {
        XCTAssertEqual(TUIGlyph.terminal(row(agent: nil)), .shell)
        XCTAssertEqual(TUIGlyph.terminal(row(agent: .codex)), .running)
        XCTAssertEqual(TUIGlyph.terminal(row(agent: .claude, activity: activity(.working))), .working)
        XCTAssertEqual(TUIGlyph.terminal(row(agent: .claude, activity: activity(.idle))), .idle)
        XCTAssertEqual(TUIGlyph.terminal(row(agent: .claude, activity: activity(.waiting))), .needsYou)
    }

    func testAConvertedTerminalIsNamedAfterItsAgent() {
        XCTAssertEqual(row(agent: nil).displayTitle, "p")
        XCTAssertEqual(row(agent: .claude).displayTitle, AgentKind.claude.shortName)
    }

    func testAnExitedTerminalIsPlainAgainWhateverItsLastSample() {
        var exited = row(agent: .claude, activity: activity(.waiting))
        exited.state = .exited(0)
        XCTAssertNil(exited.runningAgent)
        XCTAssertEqual(exited.displayTitle, "p")
        XCTAssertFalse(exited.agentIsWorking)
        XCTAssertEqual(TUIGlyph.terminal(exited), .shell)
        XCTAssertNil(AttentionList.Input(terminal: exited, project: "linkC"))
    }

    @MainActor
    func testTheStoreKeepsActivityOnlyWhileAnAgentRuns() {
        let store = ShellTerminalStore()
        store.add(id: "t1", cwd: "/p", title: "p")
        store.updateDetectedAgent(id: "t1", agent: .claude, activity: activity(.working))
        XCTAssertEqual(store.row(id: "t1")?.agentActivity?.state, .working)
        store.updateDetectedAgent(id: "t1", agent: nil, activity: activity(.working))
        XCTAssertNil(store.row(id: "t1")?.detectedAgent)
        XCTAssertNil(store.row(id: "t1")?.agentActivity, "no agent, no activity")
    }

    func testAWaitingTerminalJoinsTheAttentionList() {
        let waiting = row(agent: .claude, activity: activity(.waiting))
        let input = AttentionList.Input(terminal: waiting, project: "linkC")
        XCTAssertEqual(input?.since, since)
        let items = AttentionList.build([input].compactMap { $0 })
        XCTAssertEqual(items.map(\.id), ["t1"])
        XCTAssertEqual(items.first?.status, .needsYou)
        XCTAssertEqual(items.first?.title, AgentKind.claude.shortName)

        XCTAssertNil(AttentionList.Input(terminal: row(agent: .claude, activity: activity(.working)), project: "linkC"))
        XCTAssertNil(AttentionList.Input(terminal: row(agent: nil), project: "linkC"))
    }

    func testAConvertedTerminalLightsItsProjectDot() {
        func dot(_ shell: ShellRow) -> ProjectDot? {
            SidebarModel.projects(inputs: [], shells: [shell], filed: ["t1": "/p"], order: ["/p"],
                                  expandOverrides: [:], selectedId: nil).projects.first?.dot
        }
        XCTAssertEqual(dot(row(agent: nil)), ProjectDot.none)
        XCTAssertEqual(dot(row(agent: .claude, activity: activity(.working))), .working)
        XCTAssertEqual(dot(row(agent: .claude, activity: activity(.waiting))), .attention)
    }

    func testAWorkingConvertedTerminalTabAsksBeforeClosing() {
        let tabs = ProjectTabs.tabs(project: "/p", sessions: [], shells: [row(agent: .claude, activity: activity(.working))],
                                    filed: ["t1": "/p"], titles: [:], boardAdded: true)
        let tab = tabs.first { $0.id == "t1" }
        XCTAssertEqual(tab?.isWorking, true)
        XCTAssertEqual(tab?.title, AgentKind.claude.shortName)
    }
}
