import JavaScriptCore
import XCTest
@testable import LinkCKit

/// The one JavaScript machine every mod runs in, and its time limit.
@MainActor
final class ModMachineTests: XCTestCase {
    func testARunawayScriptIsCutOffAndSaysSo() throws {
        let machine = try ModMachine(timeLimit: 0.25)
        let context = machine.makeContext()
        machine.beginRun()
        let started = Date()
        context.evaluateScript("while (true) {}")
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertNotNil(context.exception)
        XCTAssertTrue(machine.endRun(), "the limit should have cut the script off")
        XCTAssertGreaterThan(elapsed, 0.2)
        XCTAssertLessThan(elapsed, 3)
    }

    func testAScriptThatFinishesInTimeIsLeftAlone() throws {
        let machine = try ModMachine(timeLimit: 0.25)
        let context = machine.makeContext()
        machine.beginRun()
        let sum = context.evaluateScript("let s = 0; for (let i = 0; i < 100000; i++) { s += i } s")
        XCTAssertNil(context.exception)
        XCTAssertFalse(machine.endRun())
        XCTAssertEqual(sum?.toInt32(), 704982704)
    }

    func testTheMachineKeepsWorkingAfterACutOff() throws {
        let machine = try ModMachine(timeLimit: 0.1)
        let runaway = machine.makeContext()
        machine.beginRun()
        runaway.evaluateScript("for (;;) {}")
        XCTAssertTrue(machine.endRun())

        let other = machine.makeContext()
        machine.beginRun()
        XCTAssertEqual(other.evaluateScript("40 + 2")?.toInt32(), 42)
        XCTAssertFalse(machine.endRun())
    }

    func testEveryContextSharesOneVirtualMachine() throws {
        let machine = try ModMachine(timeLimit: 0.25)
        XCTAssertTrue(machine.makeContext().virtualMachine === machine.makeContext().virtualMachine)
    }
}
