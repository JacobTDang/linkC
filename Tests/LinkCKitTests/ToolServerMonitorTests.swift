import XCTest
@testable import LinkCKit

/// Settings > Servers: the rows, and what close does.
@MainActor
final class ToolServerMonitorTests: XCTestCase {
    /// What the readings answer, and what was stopped.
    @MainActor
    private final class World {
        var copies: [ToolServerCopy] = []
        var openCalls: Int? = 0
        var stopped: [[ToolServerCopy]] = []
        var survivors = 0
        var readFailure: Error?
        var sessionCount = 1

        func servers() throws -> [UserToolServer] {
            if let readFailure { throw readFailure }
            return [.init(name: "sums", isRemote: false), .init(name: "web", isRemote: true)]
        }

        func stop(_ copies: [ToolServerCopy]) -> Int {
            stopped.append(copies)
            self.copies.removeAll { copy in copies.contains(copy) }
            return copies.count - survivors
        }
    }

    private let world = World()

    private func makeMonitor() -> ToolServerMonitor {
        ToolServerMonitor(source: ToolServerMonitor.Source(
            servers: { [world] in try await world.servers() },
            copies: { [world] in await (world.copies, world.sessionCount) },
            openCalls: { [world] _ in await world.openCalls },
            stop: { [world] copies in await world.stop(copies) }))
    }

    private func copy(_ pid: pid_t, standIn: Bool = false, running: Bool = true, megabytes: UInt64 = 100) -> ToolServerCopy {
        ToolServerCopy(name: "sums", sessionId: "s", process: .init(pid: pid, started: .init(seconds: 1, microseconds: 0)),
                       isStandIn: standIn, below: running ? [.init(pid: pid + 1, started: .init(seconds: 1, microseconds: 0))] : [],
                       memory: running ? megabytes << 20 : 0)
    }

    private func detail(_ monitor: ToolServerMonitor, off: Bool = false) -> String {
        monitor.detail(of: monitor.servers[0], isOn: !off)
    }

    func testARowSaysHowManyRunAndTheirMemory() async {
        world.copies = [copy(1), copy(3, megabytes: 200)]
        let monitor = makeMonitor()
        await monitor.refresh()
        XCTAssertEqual(monitor.servers.map(\.name), ["sums", "web"])
        XCTAssertEqual(detail(monitor), "2 running, 300 MB. A closed copy stays disconnected until /mcp > Reconnect in its session.")
        XCTAssertTrue(monitor.canClose("sums"))
        XCTAssertEqual(monitor.detail(of: monitor.servers[1], isOn: true), "Remote: nothing runs on this Mac.")
        XCTAssertFalse(monitor.canClose("web"))
    }

    func testStandInsThatWaitAreNotCountedAsRunning() async {
        world.copies = [copy(1, standIn: true, megabytes: 2048), copy(3, standIn: true, running: false)]
        let monitor = makeMonitor()
        await monitor.refresh()
        XCTAssertEqual(detail(monitor), "1 running, 2.0 GB. 1 waiting for a call. A closed copy starts again at its next call.")
        world.copies = [copy(3, standIn: true, running: false)]
        await monitor.refresh()
        XCTAssertEqual(detail(monitor), "None running. 1 waiting for a call.")
        XCTAssertFalse(monitor.canClose("sums"))
    }

    func testBothKindsAreToldApartInWhatClosingDoes() async {
        world.copies = [copy(1, standIn: true), copy(3)]
        let monitor = makeMonitor()
        await monitor.refresh()
        XCTAssertEqual(detail(monitor), "2 running, 200 MB. Closed: 1 starts again at its next call, 1 stays disconnected "
                       + "until /mcp > Reconnect in its session.")
    }

    /// Some servers turn into another program as they start, so finding none does not prove there is none.
    func testNoCopyFoundIsNotSaidToBeNoneRunning() async {
        let monitor = makeMonitor()
        await monitor.refresh()
        XCTAssertEqual(detail(monitor), "No running copy recognised.")
        world.sessionCount = 0
        await monitor.refresh()
        XCTAssertEqual(detail(monitor), "None running.")
    }

    func testAnOffServerSaysTheOpenSessionsKeepIt() async {
        world.copies = [copy(1)]
        let monitor = makeMonitor()
        await monitor.refresh()
        XCTAssertTrue(detail(monitor, off: true).hasPrefix("Off for sessions opened or restarted from now on. 1 running, 100 MB."))
    }

    func testCloseStopsTheCopiesAndSaysSo() async {
        world.copies = [copy(1), copy(3, standIn: true, running: false)]
        let monitor = makeMonitor()
        await monitor.refresh()
        await monitor.close("sums")
        XCTAssertEqual(world.stopped.map { $0.map(\.process.pid) }, [[1]], "a stand-in with nothing running has nothing to close")
        XCTAssertEqual(monitor.outcome["sums"], .closed(1))
    }

    func testTheWordAboutAClosedCopyGoesWhenOneRunsAgain() async {
        world.copies = [copy(1)]
        let monitor = makeMonitor()
        await monitor.refresh()
        await monitor.close("sums")
        await monitor.refresh()
        XCTAssertEqual(monitor.outcome["sums"], .closed(1))
        world.copies = [copy(5)]
        await monitor.refresh()
        XCTAssertNil(monitor.outcome["sums"])
    }

    func testACallInProgressIsAskedAboutFirst() async {
        world.copies = [copy(1)]
        world.openCalls = 2
        let monitor = makeMonitor()
        await monitor.refresh()
        await monitor.close("sums")
        XCTAssertEqual(monitor.outcome["sums"], .asks("2 calls in progress will fail."))
        XCTAssertTrue(world.stopped.isEmpty)
        monitor.keep("sums")
        XCTAssertNil(monitor.outcome["sums"])
        await monitor.close("sums")
        await monitor.close("sums", confirmed: true)
        XCTAssertEqual(world.stopped.count, 1)
    }

    func testASessionLinkCCannotReadIsAskedAboutToo() async {
        world.copies = [copy(1)]
        world.openCalls = nil
        let monitor = makeMonitor()
        await monitor.refresh()
        await monitor.close("sums")
        XCTAssertEqual(monitor.outcome["sums"], .asks("linkC cannot tell if a call is in progress."))
        XCTAssertTrue(world.stopped.isEmpty)
    }

    func testAServerOnlyCodexHasSaysWhatIsNotCovered() {
        let server = UserToolServer(name: "maps", isRemote: false, inClaude: false, inCodex: true)
        XCTAssertEqual(makeMonitor().detail(of: server, isOn: true), "Codex only: its copies are not counted or closed here.")
    }

    func testCopiesThatDoNotStopAreReported() async {
        world.copies = [copy(1), copy(3)]
        world.survivors = 1
        let monitor = makeMonitor()
        await monitor.refresh()
        await monitor.close("sums")
        XCTAssertEqual(monitor.outcome["sums"], .failed("1 of 2 copies did not stop."))
    }

    func testAConfigThatCannotBeReadIsShown() async {
        world.readFailure = LinkCError.process("no such file")
        let monitor = makeMonitor()
        await monitor.refresh()
        XCTAssertTrue(monitor.problem?.contains("no such file") == true)
        XCTAssertTrue(monitor.servers.isEmpty)
        world.readFailure = nil
        await monitor.refresh()
        XCTAssertNil(monitor.problem)
    }
}
