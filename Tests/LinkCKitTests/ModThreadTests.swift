import XCTest
@testable import LinkCKit

/// The thread JavaScript runs on, and how it asks the main actor something.
@MainActor
final class ModThreadTests: XCTestCase {
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var _values: [Int] = []
        private weak var _thread: Thread?
        var values: [Int] { lock.withLock { _values } }
        /// Whether the thread noted is still there to run anything.
        var isAlive: Bool { lock.withLock { _thread.map { !$0.isFinished } ?? false } }
        func add(_ value: Int) { lock.withLock { _values.append(value) } }
        func noteThread() { lock.withLock { _thread = Thread.current } }
    }

    func testAThreadRunsWhatItIsGivenInOrderAndEndsWhenItIsLetGo() async throws {
        let seen = Seen()
        var thread: ModThread? = ModThread(name: "test")
        for n in 0..<200 { thread?.perform { seen.add(n) } }
        try thread?.sync { seen.noteThread() }
        XCTAssertEqual(seen.values, Array(0..<200))
        XCTAssertTrue(seen.isAlive)

        thread = nil
        let deadline = Date().addingTimeInterval(10)
        while seen.isAlive, Date() < deadline { try await Task.sleep(for: .milliseconds(2)) }
        XCTAssertFalse(seen.isAlive)
    }

    func testAQuestionIsAnsweredOnTheMainActorAndAnErrorComesBack() async throws {
        let (thread, gate) = (ModThread(name: "test"), ModMainGate())
        let answer = await withCheckedContinuation { continuation in
            thread.perform {
                let onMain = Result { try gate.ask { Thread.isMainThread } }
                let failed = Result { try gate.ask { () -> Bool in throw ModFailure(message: "no") } }
                continuation.resume(returning: (onMain, failed))
            }
        }
        XCTAssertTrue(try answer.0.get())
        XCTAssertThrowsError(try answer.1.get()) { XCTAssertEqual($0 as? ModFailure, ModFailure(message: "no")) }
    }

    func testTheMainThreadAnswersWhileItWaits() {
        let (thread, gate, seen) = (ModThread(name: "test"), ModMainGate(), Seen())
        thread.perform {
            for n in 0..<50 { if let answer = try? gate.ask({ n * 2 }) { seen.add(answer) } }
            gate.ring()
        }
        XCTAssertTrue(gate.serve(for: 10) { seen.values.count == 50 })
        XCTAssertEqual(seen.values, (0..<50).map { $0 * 2 })
    }

    func testTheMainThreadGivesUpOnWhatNeverEnds() {
        let started = Date()
        XCTAssertFalse(ModMainGate().serve(for: 0.05) { false })
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }
}
