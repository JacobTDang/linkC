import XCTest
@testable import LinkCKit

@MainActor
final class LoginItemStatusTests: XCTestCase {
    /// macOS answers through another process: on the main thread, Settings would not open until it had.
    func testTheStatusIsReadOffTheMainThreadAndIsUnknownUntilThen() async {
        let onMain = Box<Bool?>(nil)
        let status = LoginItemStatus(read: { onMain.set(Thread.isMainThread); return true }, write: { _ in })
        XCTAssertNil(status.isEnabled)
        await status.refresh()
        XCTAssertEqual(status.isEnabled, true)
        XCTAssertEqual(onMain.value, false)
    }

    func testAChangeShowsAtOnceAndEndsOnWhatTheSystemSays() async throws {
        let system = Box(false)
        let status = LoginItemStatus(read: { system.value }, write: { system.set($0) })
        await status.refresh()
        try await status.set(true)
        XCTAssertEqual(status.isEnabled, true)
        XCTAssertFalse(status.isChanging)
    }

    func testARefusedChangeGoesBackAndSaysWhy() async {
        struct Refused: Error {}
        let status = LoginItemStatus(read: { false }, write: { _ in throw Refused() })
        await status.refresh()
        do {
            try await status.set(true)
            XCTFail("the refusal must reach the caller")
        } catch {
            XCTAssertTrue(error is Refused)
        }
        XCTAssertEqual(status.isEnabled, false)
        XCTAssertFalse(status.isChanging)
    }

    /// Settings opens and reads; the user flips the switch before the answer comes.
    func testAReadThatBeganBeforeAChangeDoesNotUndoIt() async throws {
        let gate = DispatchSemaphore(value: 0)
        let reads = Box(0)
        let status = LoginItemStatus(read: {
            let first = reads.value == 0
            reads.set(reads.value + 1)
            if first { gate.wait(); return false }
            return true
        }, write: { _ in })
        let slow = Task { await status.refresh() }
        while reads.value == 0 { await Task.yield() }
        try await status.set(true)
        gate.signal()
        await slow.value
        XCTAssertEqual(status.isEnabled, true)
    }
}

private final class Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func set(_ value: Value) { lock.withLock { stored = value } }
}
