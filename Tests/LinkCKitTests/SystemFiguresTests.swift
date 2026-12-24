import XCTest
@testable import LinkCKit

/// The arithmetic between two looks at the Mac: processor load, network rates and linkC's process tree.
final class SystemFiguresTests: XCTestCase {
    private func core(user: UInt32 = 0, system: UInt32 = 0, idle: UInt32 = 0, nice: UInt32 = 0) -> SystemSample.Core {
        SystemSample.Core(user: user, system: system, idle: idle, nice: nice)
    }

    private func figures(_ previous: SystemSample, _ current: SystemSample) -> SystemFigures {
        SystemFigures(from: previous, to: current)
    }

    // MARK: - Processors

    func testEachCoresBusyShareGivesThePercentAndTheCoresInUse() throws {
        let before = SystemSample(time: 10, cores: [core(user: 100, system: 100, idle: 100, nice: 100), core(), core(), core()])
        let after = SystemSample(time: 12, cores: [
            core(user: 150, system: 125, idle: 100, nice: 125),   // 100 busy of 100
            core(user: 25, system: 25, idle: 50),                 // half
            core(idle: 80),                                       // idle
            core(user: 10, idle: 30),                             // a quarter
        ])
        let now = figures(before, after)
        XCTAssertEqual(try XCTUnwrap(now.coreLoads), [1, 0.5, 0, 0.25])
        XCTAssertEqual(try XCTUnwrap(now.coresInUse), 1.75, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(now.cpuPercent), 43.75, accuracy: 1e-9)
    }

    func testTickCountersThatWrappedAt32BitsStillCount() throws {
        let before = SystemSample(time: 0, cores: [core(user: .max - 9, idle: .max - 29)])
        let after = SystemSample(time: 2, cores: [core(user: 10, idle: 30)])   // 20 busy, 60 idle
        XCTAssertEqual(try XCTUnwrap(figures(before, after).coreLoads), [0.25])
    }

    func testCoresThatCannotBeComparedSayNothing() {
        let one = SystemSample(time: 0, cores: [core(idle: 1)])
        XCTAssertNil(figures(SystemSample(time: 0), one).coreLoads, "the first reading was refused")
        XCTAssertNil(figures(one, SystemSample(time: 2)).coreLoads, "the second reading was refused")
        XCTAssertNil(figures(one, SystemSample(time: 2, cores: [core(), core()])).cpuPercent)
        XCTAssertNil(figures(one, one).coresInUse, "no tick passed, so there is no load to speak of")
    }

    // MARK: - Network

    private func traffic(_ bytesIn: UInt32, _ bytesOut: UInt32) -> SystemSample.Interface {
        SystemSample.Interface(bytesIn: bytesIn, bytesOut: bytesOut)
    }

    func testTheRateSumsEveryInterfaceOverTheTimeBetweenReadings() throws {
        let before = SystemSample(time: 100, interfaces: ["en0": traffic(1000, 500), "en5": traffic(0, 0)])
        let after = SystemSample(time: 102, interfaces: ["en0": traffic(5000, 700), "en5": traffic(2000, 100)])
        let now = figures(before, after)
        XCTAssertEqual(try XCTUnwrap(now.bytesInPerSecond), 3000)
        XCTAssertEqual(try XCTUnwrap(now.bytesOutPerSecond), 150)
    }

    func testACounterThatWrappedAt32BitsStillCounts() throws {
        let before = SystemSample(time: 0, interfaces: ["en0": traffic(.max - 999, .max)])
        let after = SystemSample(time: 2, interfaces: ["en0": traffic(3000, 1999)])
        let now = figures(before, after)
        XCTAssertEqual(try XCTUnwrap(now.bytesInPerSecond), 2000)
        XCTAssertEqual(try XCTUnwrap(now.bytesOutPerSecond), 1000)
    }

    func testACounterThatWasResetCountsAsNone() throws {
        // Read as a wrap, a fall from 1 GB to nothing in 2 s is over 10 Gbit/s: the interface started again.
        let before = SystemSample(time: 0, interfaces: ["en0": traffic(1_000_000_000, 100), "en1": traffic(0, 0)])
        let after = SystemSample(time: 2, interfaces: ["en0": traffic(10, 300), "en1": traffic(400, 0)])
        let now = figures(before, after)
        XCTAssertEqual(try XCTUnwrap(now.bytesInPerSecond), 200, "en1's traffic still counts")
        XCTAssertEqual(try XCTUnwrap(now.bytesOutPerSecond), 100)
    }

    func testAnInterfaceThatAppearedOrLeftCountsNothing() throws {
        let before = SystemSample(time: 0, interfaces: ["en0": traffic(0, 0), "en1": traffic(50, 50)])
        let after = SystemSample(time: 1, interfaces: ["en0": traffic(10, 20), "en2": traffic(9_000, 9_000)])
        let now = figures(before, after)
        XCTAssertEqual(try XCTUnwrap(now.bytesInPerSecond), 10)
        XCTAssertEqual(try XCTUnwrap(now.bytesOutPerSecond), 20)
    }

    func testARefusedNetworkReadingSaysNothing() {
        let some = SystemSample(time: 0, interfaces: [:])
        XCTAssertNil(figures(SystemSample(time: 0), some).bytesInPerSecond)
        XCTAssertNil(figures(some, SystemSample(time: 2)).bytesOutPerSecond)
    }

    // MARK: - linkC's processes

    private func process(cpu: TimeInterval, started: TimeInterval, memory: UInt64 = 0) -> SystemSample.Process {
        SystemSample.Process(cpuTime: cpu, started: started, memory: memory)
    }

    func testTheTreesCoresAreItsCPUTimeOverTheTimeBetweenReadings() throws {
        let before = SystemSample(time: 100, processes: [
            1: process(cpu: 10, started: 50, memory: 1),
            2: process(cpu: 500, started: 20, memory: 1),   // gone by the next reading
        ])
        let after = SystemSample(time: 102, processes: [
            1: process(cpu: 13, started: 50, memory: 1000),
            3: process(cpu: 1, started: 101, memory: 200),  // started since: all its time counts
            4: process(cpu: 900, started: 30, memory: 30),  // long running, only now under linkC: nothing
        ])
        let now = figures(before, after)
        XCTAssertEqual(try XCTUnwrap(now.linkCCores), 2, accuracy: 1e-9)
        XCTAssertEqual(now.linkCMemory, 1230, "memory is every process there now")
    }

    func testAReusedProcessNumberIsANewProcess() throws {
        let before = SystemSample(time: 100, processes: [7: process(cpu: 80, started: 10)])
        let after = SystemSample(time: 102, processes: [7: process(cpu: 1, started: 101)])
        XCTAssertEqual(try XCTUnwrap(figures(before, after).linkCCores), 0.5, accuracy: 1e-9)
    }

    func testARefusedProcessListSaysNothing() {
        let some = SystemSample(time: 0, processes: [1: process(cpu: 1, started: 0, memory: 5)])
        XCTAssertNil(figures(SystemSample(time: 0), some).linkCCores)
        XCTAssertEqual(figures(SystemSample(time: 0), some).linkCMemory, 5, "memory needs only the later reading")
        XCTAssertNil(figures(some, SystemSample(time: 2)).linkCCores)
        XCTAssertNil(figures(some, SystemSample(time: 2)).linkCMemory)
    }

    // MARK: - Memory

    func testMemoryComesFromTheLaterReading() {
        let before = SystemSample(time: 0, memoryUsed: 1, memoryTotal: 100, swapUsed: 2, pressure: .normal)
        let after = SystemSample(time: 2, memoryUsed: 60, memoryTotal: 100, swapUsed: 7, pressure: .warning)
        let now = figures(before, after)
        XCTAssertEqual(now.memoryUsed, 60)
        XCTAssertEqual(now.memoryTotal, 100)
        XCTAssertEqual(now.swapUsed, 7)
        XCTAssertEqual(now.pressure, .warning)
    }

    // MARK: - linkC itself

    func testLinkCItselfIsToldApartFromWhatRunsInIt() throws {
        let process = { (cpu: Double, memory: UInt64) in SystemSample.Process(cpuTime: cpu, started: 1, memory: memory) }
        let before = SystemSample(time: 10, processes: [1: process(5, 200), 2: process(0, 900)], app: 1)
        let after = SystemSample(time: 12, processes: [1: process(5.5, 210), 2: process(6, 1000)], app: 1)
        let now = figures(before, after)
        XCTAssertEqual(try XCTUnwrap(now.appCores), 0.25, accuracy: 1e-9)
        XCTAssertEqual(now.appMemory, 210)
        XCTAssertEqual(try XCTUnwrap(now.linkCCores), 3.25, accuracy: 1e-9)
        XCTAssertEqual(now.linkCMemory, 1210)
        XCTAssertNil(figures(before, SystemSample(time: 12)).appMemory, "the processes were refused")
    }
}
