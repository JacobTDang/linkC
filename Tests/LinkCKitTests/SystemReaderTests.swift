import XCTest
@testable import LinkCKit

/// The real kernel readings on this Mac: sane sizes, and units that turn a busy process into about one core.
final class SystemReaderTests: XCTestCase {
    func testTheReadingsMatchThisMac() throws {
        let sample = SystemReader().sample()
        XCTAssertEqual(sample.cores?.count, ProcessInfo.processInfo.processorCount)
        XCTAssertEqual(sample.memoryTotal, ProcessInfo.processInfo.physicalMemory)
        let used = try XCTUnwrap(sample.memoryUsed)
        XCTAssertGreaterThan(used, 1 << 30)
        XCTAssertLessThanOrEqual(used, ProcessInfo.processInfo.physicalMemory)
        XCTAssertNotNil(sample.swapUsed)
        XCTAssertNotNil(sample.pressure)
        XCTAssertTrue(try XCTUnwrap(sample.interfaces).keys.allSatisfy { $0.hasPrefix("en") })
        let own = try XCTUnwrap(sample.processes?[getpid()])
        XCTAssertGreaterThan(own.memory, 1 << 20)
        XCTAssertLessThan(own.started, sample.time)
        XCTAssertLessThan(sample.time - own.started, 24 * 3600, "both are on the same clock")
    }

    func testABusyChildRaisesTheTreesCores() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "while :; do :; done"]
        try child.run()
        defer {
            child.terminate()
            child.waitUntilExit()
        }
        let reader = SystemReader()
        let before = reader.sample()
        Thread.sleep(forTimeInterval: 1)
        let after = reader.sample()
        XCTAssertNotNil(after.processes?[child.processIdentifier], "the child is in the tree")
        XCTAssertEqual(after.processes?[child.processIdentifier]?.parent, getpid())
        XCTAssertEqual(after.processes?[child.processIdentifier]?.name, "bash", "what macOS runs as /bin/sh")
        let cores = try XCTUnwrap(SystemFigures(from: before, to: after).linkCCores)
        XCTAssertGreaterThan(cores, 0.3, "a spinning child takes most of a core, even on a busy Mac")
        XCTAssertLessThan(cores, Double(ProcessInfo.processInfo.processorCount) + 0.5, "the units are seconds")
    }

    func testAProcessOutsideTheTreeIsNotCounted() throws {
        let sample = SystemReader().sample()
        XCTAssertNil(sample.processes?[getppid()])
        XCTAssertNil(sample.processes?[1])
    }
}
