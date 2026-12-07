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
        XCTAssertNotNil(machine.endRun(), "the limit should have cut the script off")
        XCTAssertGreaterThan(elapsed, 0.2)
        XCTAssertLessThan(elapsed, 3)
    }

    func testAScriptThatFinishesInTimeIsLeftAlone() throws {
        let machine = try ModMachine(timeLimit: 0.25)
        let context = machine.makeContext()
        machine.beginRun()
        let sum = context.evaluateScript("let s = 0; for (let i = 0; i < 100000; i++) { s += i } s")
        XCTAssertNil(context.exception)
        XCTAssertNil(machine.endRun())
        XCTAssertEqual(sum?.toInt32(), 704982704)
    }

    func testTheMachineKeepsWorkingAfterACutOff() throws {
        let machine = try ModMachine(timeLimit: 0.1)
        let runaway = machine.makeContext()
        machine.beginRun()
        runaway.evaluateScript("for (;;) {}")
        XCTAssertNotNil(machine.endRun())

        let other = machine.makeContext()
        machine.beginRun()
        XCTAssertEqual(other.evaluateScript("40 + 2")?.toInt32(), 42)
        XCTAssertNil(machine.endRun())
    }

    func testEveryContextSharesOneVirtualMachine() throws {
        let machine = try ModMachine(timeLimit: 0.25)
        XCTAssertTrue(machine.makeContext().virtualMachine === machine.makeContext().virtualMachine)
    }

    // MARK: - Where a cut-off script was

    func testACutOffSaysWhichFileAndWhereAbouts() throws {
        let machine = try ModMachine(timeLimit: 0.1)
        let context = machine.makeContext()
        machine.beginRun()
        context.evaluateScript("(function () {\n  let i = 0\n  for (;;) {\n    i++\n    Math.sqrt(i)\n  }\n})()", withSourceURL: URL(string: "spin.ts"))
        let stop = try XCTUnwrap(machine.endRun())
        XCTAssertEqual(stop.file, "spin.ts")
        XCTAssertTrue((1...7).contains(try XCTUnwrap(stop.line)), "the line is in the script: \(stop)")
    }

    func testTheFileIsTheOneTheRunawayCodeIsIn() throws {
        let machine = try ModMachine(timeLimit: 0.1)
        let context = machine.makeContext()
        let spin = try XCTUnwrap(context.evaluateScript("(function () {\n  for (;;) {}\n})", withSourceURL: URL(string: "lib/spin%20here.ts")))
        let caller = try XCTUnwrap(context.evaluateScript("(function (f) {\n  f()\n})", withSourceURL: URL(string: "index.ts")))
        machine.beginRun()
        caller.call(withArguments: [spin])
        let stop = try XCTUnwrap(machine.endRun())
        XCTAssertEqual(stop.file, "lib/spin here.ts", "the innermost frame, not the entry that called it, and a decoded name")
    }

    func testTheFirstFrameWithAPlaceIsTheLocation() {
        let text = "#0 [native code]\n#1 spin() at lib/a%20b.ts:12\n#2 () at index.ts:3"
        XCTAssertEqual(ModMachine.location(inBacktrace: text), ModMachine.CutOff(file: "lib/a b.ts", line: 12))
        XCTAssertEqual(ModMachine.location(inBacktrace: "#0 [native code]"), ModMachine.CutOff(file: nil, line: nil))
        XCTAssertEqual(ModMachine.location(inBacktrace: ""), ModMachine.CutOff(file: nil, line: nil))
    }

    // MARK: - Lifetime

    func testTheLimitStillWorksWhileAContextOutlivesItsMachine() throws {
        var machine: ModMachine? = try ModMachine(timeLimit: 0.1)
        let context = try XCTUnwrap(machine?.makeContext())
        machine = nil
        // The watchdog's callback reaches the machine's state through the virtual machine, which the
        // context keeps alive: nothing it points at may be gone.
        context.evaluateScript("for (;;) {}")
        XCTAssertNotNil(context.exception, "the script was still stopped")
    }
}
