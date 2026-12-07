import Foundation

/// The recognizer tasks of one dictation. A recognizer settles its words only when its audio ends, so dictation
/// ends the audio at each pause and starts the next task while the one before it is still settling. Results
/// then arrive from several tasks in any order; this puts them back into the order the words were spoken.
///
/// - Only the newest task's partial words are shown.
/// - Settled words are released strictly in task order, each task once, however the results arrive.
/// - A task that heard nothing releases those behind it.
/// - What is still unsettled when waiting ends is handed back, never dropped.
///
/// It holds no recognizer: `SpeechDictationEngine` feeds it what its tasks report and sends on what it returns.
public struct RecognitionMux: Equatable, Sendable {
    /// What goes on to the controller, as `DictationEvent`s.
    public enum Output: Equatable, Sendable {
        case partial(String)
        case final(String)
    }

    private enum Phase: Equatable {
        /// Still listening or settling, and what it has heard so far.
        case live(partial: String)
        /// Done, waiting for the tasks before it.
        case settled(String)
    }

    private struct Task: Equatable {
        let number: Int
        var phase: Phase
    }

    /// The tasks whose words have not been released, oldest first.
    private var tasks: [Task] = []

    /// The number of the newest task, 0 before the first.
    public private(set) var newest = 0
    /// The audio has ended for good: no task follows the last.
    public private(set) var isStopping = false

    public init() {}

    /// Starts the next task, which becomes the newest. The one before it keeps settling.
    public mutating func begin() -> Int {
        newest += 1
        tasks.append(Task(number: newest, phase: .live(partial: "")))
        return newest
    }

    /// Whether the newest task is done while the dictation goes on, so another has to start to keep listening.
    public var needsTask: Bool {
        guard !isStopping else { return false }
        guard let last = tasks.last, last.number == newest, case .live = last.phase else { return true }
        return false
    }

    /// The audio has ended for good.
    public mutating func stop() {
        isStopping = true
    }

    /// Tasks whose words have not been released.
    public var pending: Int { tasks.count }

    /// Stopping, with every task's words released: nothing is left to wait for.
    public var isSettled: Bool { isStopping && tasks.isEmpty }

    /// Task `number` has heard `text` so far. Every task's words are kept, in case it never settles, but only
    /// the newest task's are shown.
    public mutating func partial(_ text: String, task number: Int) -> [Output] {
        guard let index = index(of: number), case .live = tasks[index].phase else { return [] }
        tasks[index].phase = .live(partial: text)
        return number == newest ? [.partial(text)] : []
    }

    /// Task `number` is done, and `text` is what it heard. Returns what that releases.
    public mutating func final(_ text: String, task number: Int) -> [Output] {
        guard let index = index(of: number), case .live(let heard) = tasks[index].phase else { return [] }
        // An empty result after words were heard is the recognizer going quiet, not the words being taken back.
        tasks[index].phase = .settled(text.isEmpty ? heard : text)
        return release()
    }

    /// Task `number` ended having heard nothing it could use. Returns what that releases.
    public mutating func silent(task number: Int) -> [Output] {
        final("", task: number)
    }

    /// The words not yet released, oldest first: each live task's partial and each settled task's final.
    public var unsettledWords: [String] {
        tasks.compactMap { task in
            let text: String
            switch task.phase {
            case .live(let partial): text = partial
            case .settled(let final): text = final
            }
            return text.isEmpty ? nil : text
        }
    }

    /// Ends the wait: hands back `unsettledWords` and forgets every task, so results that still arrive are ignored.
    public mutating func abandon() -> [String] {
        defer { tasks = [] }
        return unsettledWords
    }

    private func index(of number: Int) -> Int? {
        tasks.firstIndex { $0.number == number }
    }

    /// The settled tasks at the front, in order. The final clears what the controller shows, so the newest task's
    /// words are shown again after an older task's.
    private mutating func release() -> [Output] {
        var released: [Output] = []
        while let first = tasks.first, case .settled(let text) = first.phase {
            tasks.removeFirst()
            if !text.isEmpty { released.append(.final(text)) }
        }
        if !released.isEmpty, let last = tasks.last, last.number == newest,
           case .live(let partial) = last.phase, !partial.isEmpty {
            released.append(.partial(partial))
        }
        return released
    }
}
