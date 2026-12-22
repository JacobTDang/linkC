import Foundation
import os

/// A thread of its own for JavaScript, which runs what it is given one piece at a time, in order. Each mod has one
/// (it is the executor of the mod's `ModWorker`), and Sucrase has one.
///
/// It is a thread and not a dispatch queue for two reasons. JavaScriptCore collects garbage from timers on the run
/// loop of the thread that made the virtual machine: on a queue they would never fire, and on the main thread they
/// would wait there for the mod's lock. And a queue's threads have a 512 KB stack, so a mod that recurses as deep as
/// it could on the main thread would overflow: this one has the main thread's 8 MB.
final class ModThread: SerialExecutor {
    private let work = Work()

    init(name: String) {
        let thread = Thread { [work] in work.run() }
        thread.name = name
        thread.stackSize = 8 * 1024 * 1024
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// The thread ends once what it was given has run.
    deinit { work.finish() }

    func perform(_ body: @escaping @Sendable () -> Void) { work.add(body) }

    /// Runs `body` on the thread and waits for it: for work that is itself on a thread that may wait, or that happens
    /// once as linkC starts.
    func sync<Value: Sendable>(_ body: @escaping @Sendable () throws -> Value) throws -> Value {
        let value = OSAllocatedUnfairLock<Result<Value, any Error>?>(initialState: nil)
        let done = DispatchSemaphore(value: 0)
        perform {
            let result = Result { try body() }
            value.withLock { $0 = result }
            done.signal()
        }
        done.wait()
        guard let result = value.withLock({ $0 }) else { throw ModFailure(message: "a mod thread gave no answer") }
        return try result.get()
    }

    func enqueue(_ job: consuming ExecutorJob) {
        let job = UnownedJob(job)
        // `self` is held until the job has run: the job's executor is an unowned reference to it.
        perform { job.runSynchronously(on: self.asUnownedSerialExecutor()) }
    }

    func asUnownedSerialExecutor() -> UnownedSerialExecutor { UnownedSerialExecutor(ordinary: self) }

    /// What waits for the thread, and its run loop. Apart from `ModThread`, so the running thread does not keep
    /// `ModThread` alive.
    private final class Work: Sendable {
        private struct State {
            var waiting: [@Sendable () -> Void] = []
            var isFinished = false
            /// The thread's run loop and the source that wakes it, while it runs.
            var wake: Wake?
        }

        /// Safe to use from any thread, though not marked so: Core Foundation documents `CFRunLoopSourceSignal`,
        /// `CFRunLoopWakeUp` and `CFRunLoopStop`, all that is called on these, as callable from any thread.
        private struct Wake: @unchecked Sendable {
            let loop: CFRunLoop
            let source: CFRunLoopSource

            func callAsFunction() {
                CFRunLoopSourceSignal(source)
                CFRunLoopWakeUp(loop)
            }
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func add(_ body: @escaping @Sendable () -> Void) {
            let wake = state.withLock { state in
                state.waiting.append(body)
                return state.wake
            }
            wake?()
        }

        func finish() {
            let wake = state.withLock { state in
                state.isFinished = true
                return state.wake
            }
            wake?()
        }

        /// The thread's whole life: its run loop runs, with JavaScriptCore's timers in it, until `finish`.
        func run() {
            var context = CFRunLoopSourceContext()
            context.info = Unmanaged.passUnretained(self).toOpaque()
            context.perform = { info in
                guard let info else { return }
                Unmanaged<Work>.fromOpaque(info).takeUnretainedValue().drain()
            }
            // The source does not keep `self`, which this call does for as long as the loop runs.
            guard let loop = CFRunLoopGetCurrent(), let source = CFRunLoopSourceCreate(nil, 0, &context) else {
                preconditionFailure("a thread always has a run loop")
            }
            CFRunLoopAddSource(loop, source, .defaultMode)
            let wake = Wake(loop: loop, source: source)
            state.withLock { $0.wake = wake }
            // What was added before there was a run loop to wake.
            wake()
            CFRunLoopRun()
            CFRunLoopSourceInvalidate(source)
        }

        private func drain() {
            while let next = state.withLock({ $0.waiting.isEmpty ? nil : $0.waiting.removeFirst() }) {
                autoreleasepool { next() }
            }
            if state.withLock({ $0.isFinished && $0.waiting.isEmpty }) { CFRunLoopStop(CFRunLoopGetCurrent()) }
        }
    }
}
