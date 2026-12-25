import XCTest
import Observation
import os
@testable import LinkCKit

/// The monitor behind the system bar reads only while it runs, and starts afresh each time.
@MainActor
final class SystemMonitorTests: XCTestCase {
    /// Samples handed out in order, the last one again once they run out, and the calls counted.
    private final class Readings: Sendable {
        private let state: OSAllocatedUnfairLock<(samples: [SystemSample], count: Int, onMainThread: Bool)>

        init(_ samples: [SystemSample]) {
            state = OSAllocatedUnfairLock(initialState: (samples, 0, false))
        }

        var count: Int { state.withLock { $0.count } }
        var onMainThread: Bool { state.withLock { $0.onMainThread } }
        func replace(with samples: [SystemSample]) { state.withLock { $0.samples = samples } }

        func read() -> SystemSample {
            let main = Thread.isMainThread
            return state.withLock { state in
                state.count += 1
                state.onMainThread = state.onMainThread || main
                return state.samples.count > 1 ? state.samples.removeFirst() : state.samples[0]
            }
        }
    }

    private final class Checks: Sendable {
        private let state: OSAllocatedUnfairLock<(results: [APIReach], count: Int)>

        init(_ results: [APIReach]) {
            state = OSAllocatedUnfairLock(initialState: (results, 0))
        }

        var count: Int { state.withLock { $0.count } }

        func check() -> APIReach {
            state.withLock { state in
                state.count += 1
                return state.results.count > 1 ? state.results.removeFirst() : state.results[0]
            }
        }
    }

    private let clock = ManualClock()

    /// A one-core Mac `seconds` in, that has been busy for `busy` of its `busy + idle` ticks since boot.
    private func sample(_ seconds: TimeInterval, busy: UInt32, idle: UInt32, used: UInt64 = 1 << 30) -> SystemSample {
        SystemSample(time: seconds, cores: [.init(user: busy, system: 0, idle: idle, nice: 0)], memoryUsed: used,
                     memoryTotal: 8 << 30, swapUsed: 0, pressure: .normal, interfaces: [:], processes: [:])
    }

    private func monitor(_ readings: Readings, _ checks: Checks = Checks([.reached(milliseconds: 9)])) -> SystemMonitor {
        SystemMonitor(read: { readings.read() }, check: { checks.check() }, clock: clock, coreCount: 1, memoryTotal: 8 << 30)
    }

    private func cpu(_ monitor: SystemMonitor) -> String {
        let layout = monitor.content.fitting(columns: 500)
        return layout.leading.first { $0.kind == .cpu }?.spans.map(\.text).joined() ?? ""
    }

    private func api(_ monitor: SystemMonitor) -> String {
        let layout = monitor.content.fitting(columns: 500)
        return (layout.leading.first { $0.kind == .api }?.spans.map(\.text).joined() ?? "")
            .trimmingCharacters(in: .whitespaces)
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(10)
        while !condition() {
            guard Date() < deadline else { return XCTFail("never happened", file: file, line: line) }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private func sleeping(_ duration: Duration) -> Bool {
        clock.pendingSleeps.contains { $0.requested == duration }
    }

    func testNothingIsReadUntilItRuns() async {
        let readings = Readings([sample(0, busy: 0, idle: 0)]), checks = Checks([.unreachable])
        let monitor = monitor(readings, checks)
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(readings.count, 0)
        XCTAssertEqual(checks.count, 0)
        XCTAssertTrue(clock.pendingSleeps.isEmpty)
        XCTAssertTrue(cpu(monitor).contains("…"))
    }

    func testRunningTakesABaselineThenASecondReadingHalfASecondOnThenOneEveryTwoSeconds() async {
        let readings = Readings([sample(0, busy: 0, idle: 0), sample(0.5, busy: 25, idle: 25),
                                 sample(2.5, busy: 225, idle: 25)])
        let monitor = monitor(readings)
        monitor.setRunning(true)
        await waitUntil { sleeping(.milliseconds(500)) }
        XCTAssertEqual(readings.count, 1)
        XCTAssertTrue(cpu(monitor).contains("…"), "one reading gives no load yet")
        clock.advance(by: .milliseconds(500))
        await waitUntil { sleeping(.seconds(2)) }
        XCTAssertEqual(readings.count, 2)
        XCTAssertTrue(cpu(monitor).contains("50%"), cpu(monitor))
        clock.advance(by: .seconds(2))
        await waitUntil { cpu(monitor).contains("100%") }
        XCTAssertEqual(readings.count, 3)
        XCTAssertFalse(readings.onMainThread, "readings run off the main thread")
        monitor.setRunning(false)
    }

    func testEachSessionsLoadShowsWhileItRunsAndGoesWhenItStops() async {
        func at(_ seconds: TimeInterval, cpu: Double) -> SystemSample {
            SystemSample(time: seconds, processes: [5: .init(cpuTime: cpu, started: 0, memory: 1 << 30, parent: 1, name: "claude")])
        }
        let monitor = monitor(Readings([at(1, cpu: 0), at(3, cpu: 2)]))
        monitor.sessions = { ["one": (title: "one", process: 5)] }
        monitor.setRunning(true)
        await waitUntil { sleeping(.milliseconds(500)) }
        XCTAssertTrue(monitor.loads.isEmpty)
        clock.advance(by: .milliseconds(500))
        await waitUntil { sleeping(.seconds(2)) }
        XCTAssertEqual(monitor.loads["one"]?.words, "1.0 cores 1.0 GB")
        monitor.setRunning(false)
        XCTAssertTrue(monitor.loads.isEmpty)
    }

    func testAskingItToRunAgainWhileItRunsChangesNothing() async {
        let readings = Readings([sample(0, busy: 0, idle: 0)])
        let monitor = monitor(readings)
        monitor.setRunning(true)
        monitor.setRunning(true)
        await waitUntil { sleeping(.milliseconds(500)) && sleeping(.seconds(30)) }
        XCTAssertEqual(readings.count, 1)
        XCTAssertEqual(clock.pendingSleeps.count, 2, "one loop for the readings, one for the API")
        monitor.setRunning(false)
    }

    func testStoppedItReadsNothingMore() async {
        let readings = Readings([sample(0, busy: 0, idle: 0), sample(0.5, busy: 1, idle: 1)])
        let checks = Checks([.reached(milliseconds: 9)])
        let monitor = monitor(readings, checks)
        monitor.setRunning(true)
        await waitUntil { sleeping(.milliseconds(500)) && sleeping(.seconds(30)) }
        monitor.setRunning(false)
        await waitUntil { clock.pendingSleeps.isEmpty }
        clock.advance(by: .seconds(600))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(readings.count, 1)
        XCTAssertEqual(checks.count, 1)
        XCTAssertTrue(clock.pendingSleeps.isEmpty)
    }

    func testRunningAgainTakesAFreshBaseline() async {
        let readings = Readings([sample(0, busy: 0, idle: 0), sample(0.5, busy: 50, idle: 0)])
        let monitor = monitor(readings)
        monitor.setRunning(true)
        await waitUntil { sleeping(.milliseconds(500)) }
        clock.advance(by: .milliseconds(500))
        await waitUntil { cpu(monitor).contains("100%") }
        monitor.setRunning(false)
        XCTAssertTrue(cpu(monitor).contains("…"), "a hidden bar keeps no old figures")
        XCTAssertEqual(api(monitor), "api …")
        await waitUntil { clock.pendingSleeps.isEmpty }
        // An hour later: the Mac was mostly busy while hidden, and is idle now.
        readings.replace(with: [sample(3600, busy: 100_000, idle: 0), sample(3600.5, busy: 100_000, idle: 50)])
        monitor.setRunning(true)
        await waitUntil { sleeping(.milliseconds(500)) }
        clock.advance(by: .milliseconds(500))
        await waitUntil { sleeping(.seconds(2)) }
        XCTAssertTrue(cpu(monitor).contains(" 0%"), "measured from the new baseline, not over the hour: \(cpu(monitor))")
        monitor.setRunning(false)
    }

    func testTheAPIIsCheckedEveryThirtySecondsAndEveryFiveAfterAFailure() async {
        let checks = Checks([.reached(milliseconds: 24), .unreachable, .reached(milliseconds: 31)])
        let monitor = monitor(Readings([sample(0, busy: 0, idle: 0)]), checks)
        monitor.setRunning(true)
        await waitUntil { sleeping(.seconds(30)) }
        XCTAssertEqual(api(monitor), "api 24 ms")
        clock.advance(by: .seconds(30))
        await waitUntil { sleeping(.seconds(5)) }
        XCTAssertEqual(api(monitor), "api unreachable")
        clock.advance(by: .seconds(5))
        await waitUntil { api(monitor) == "api 31 ms" }
        XCTAssertEqual(checks.count, 3)
        monitor.setRunning(false)
    }

    func testReadingsThatShowTheSameThingPublishNothing() async {
        // Memory moves by a few bytes, which the bar's one decimal does not show.
        let readings = Readings([sample(0, busy: 0, idle: 0), sample(0.5, busy: 50, idle: 50),
                                 sample(2.5, busy: 100, idle: 100, used: (1 << 30) + 4096)])
        let monitor = monitor(readings)
        monitor.setRunning(true)
        await waitUntil { sleeping(.milliseconds(500)) && sleeping(.seconds(30)) }
        clock.advance(by: .milliseconds(500))
        await waitUntil { cpu(monitor).contains("50%") && sleeping(.seconds(2)) }
        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking { _ = monitor.content } onChange: { changes.withLock { $0 += 1 } }
        clock.advance(by: .seconds(2))
        await waitUntil { readings.count == 3 && sleeping(.seconds(2)) }
        XCTAssertEqual(changes.withLock { $0 }, 0)
        monitor.setRunning(false)
    }
}
