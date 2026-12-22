import Foundation
import os

/// How a mod's thread asks the main actor something it needs the answer to before the mod's JavaScript goes on
/// (`$.session.list()`, `$.open`): the mod's thread waits, the main thread never does.
///
/// The one time the main thread waits for the mods is when linkC quits (`ModHost.stop`), so that each mod's
/// `unregister` has run. It answers their questions while it waits (`serve`), so the two cannot wait for each other.
final class ModMainGate: Sendable {
    private struct State {
        var questions: [@MainActor @Sendable () -> Void] = []
        var isServing = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Rung for each question, and by `ring`, while `serve` waits.
    private let bell = DispatchSemaphore(value: 0)

    /// Runs `body` on the main actor and returns what it returned, or throws what it threw. Never call it on the
    /// main thread: it would wait for itself.
    func ask<Answer: Sendable>(_ body: @escaping @MainActor @Sendable () throws -> Answer) throws -> Answer {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let answer = OSAllocatedUnfairLock<Result<Answer, any Error>?>(initialState: nil)
        let answered = DispatchSemaphore(value: 0)
        let isServing = state.withLock { state in
            state.questions.append {
                let result = Result { try body() }
                answer.withLock { $0 = result }
                answered.signal()
            }
            return state.isServing
        }
        if isServing { bell.signal() }
        DispatchQueue.main.async { MainActor.assumeIsolated { self.answerAll() } }
        answered.wait()
        guard let result = answer.withLock({ $0 }) else { throw ModFailure(message: "linkC gave no answer") }
        return try result.get()
    }

    @MainActor
    private func answerAll() {
        while let next = state.withLock({ $0.questions.isEmpty ? nil : $0.questions.removeFirst() }) { next() }
    }

    /// Has `serve` look again at what it waits for.
    func ring() { bell.signal() }

    /// Keeps the main thread here, answering questions, until `isDone` or `limit` has passed. False when it gave up.
    @MainActor
    func serve(for limit: TimeInterval, until isDone: () -> Bool) -> Bool {
        state.withLock { $0.isServing = true }
        defer { state.withLock { $0.isServing = false } }
        let deadline = DispatchTime.now() + limit
        while true {
            answerAll()
            if isDone() { return true }
            guard bell.wait(timeout: deadline) == .success else { return isDone() }
        }
    }
}
