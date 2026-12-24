import Foundation
import Observation

/// Follows which of the user's messages the terminal of a full-screen Claude Code is at, and takes it to another.
/// One for each terminal a rail is shown beside, for as long as it shows.
@MainActor
@Observable
public final class PromptRail {
    /// The message at the top of the screen; nil before any was seen there.
    public private(set) var current: Int?
    /// Whether the terminal can be taken to a message.
    public private(set) var isAvailable = false

    @ObservationIgnored private weak var session: TerminalSession?
    @ObservationIgnored private var marks: [PromptMark] = []
    @ObservationIgnored private var look: Task<Void, Never>?
    @ObservationIgnored private var jump: Task<Void, Never>?
    @ObservationIgnored private var outputs = 0
    @ObservationIgnored private let clock: any Clock<Duration>

    public init(clock: any Clock<Duration> = ContinuousClock()) {
        self.clock = clock
    }

    /// Follows `session`, whose user sent `marks`; nil follows none.
    public func follow(_ session: TerminalSession?, marks: [PromptMark]) {
        if self.session !== session {
            stop()
            self.session = session
            current = nil
            session?.terminalView.onOutput = { [weak self] in self?.hearOutput() }
        }
        if self.marks != marks { self.marks = marks }
        lookNow()
    }

    public func stop() {
        look?.cancel()
        jump?.cancel()
        look = nil
        jump = nil
        session?.terminalView.onOutput = nil
        session = nil
        if isAvailable { isAvailable = false }
    }

    /// Scrolls to message `index`. `gone` is told when the program no longer has it on its screen.
    public func go(to index: Int, gone: @escaping @MainActor () -> Void) {
        guard let session, isAvailable, marks.indices.contains(index) else { return }
        jump?.cancel()
        jump = Task { [weak self] in
            guard let end = await self?.travel(to: index, in: session) else { return }
            self?.jump = nil
            if end == .gone {
                gone()
                self?.lookNow()
            } else {
                self?.current = index
            }
        }
    }

    /// Nil when it was cancelled on the way.
    private func travel(to index: Int, in session: TerminalSession) async -> PromptJump.End? {
        let (_, columns) = session.promptScreen(whole: false)
        var jump = PromptJump(target: index, marks: marks, columns: columns)
        while !Task.isCancelled, session.isFullScreen {
            switch jump.next(session.promptScreen(whole: true).screen) {
            case .ended(let end): return end
            case .move(let move):
                let before = outputs
                session.scroll(move)
                guard await settled(since: before, after: move) else { return nil }
            }
        }
        return nil
    }

    /// Waits until the program has drawn what a move did: it answers within a frame, and takes about a millisecond
    /// for each wheel event. One that changes nothing draws nothing, so the wait has an end. False when cancelled.
    private func settled(since before: Int, after move: PromptJump.Move) async -> Bool {
        var events = 0
        if case .wheel(let count) = move { events = abs(count) }
        guard await sleep(.milliseconds(20 + events)) else { return false }
        for _ in 0..<12 {
            let seen = outputs
            guard await sleep(.milliseconds(12)) else { return false }
            if outputs == seen, seen != before { return true }
        }
        return true
    }

    private func hearOutput() {
        outputs += 1
        guard look == nil, jump == nil else { return }
        look = Task { [weak self] in
            guard await self?.sleep(.milliseconds(120)) == true else { return }
            self?.look = nil
            self?.lookNow()
        }
    }

    private func lookNow() {
        let available = session?.isFullScreen ?? false
        if isAvailable != available { isAvailable = available }
        guard available, jump == nil, let session else { return }
        let (screen, columns) = session.promptScreen(whole: false)
        // Inside a long answer at the end of the conversation none shows: the last one is being answered.
        let found = screen.current(in: marks, columns: columns, last: current) ?? (screen.prompts.isEmpty ? marks.indices.last : current)
        if current != found { current = found }
    }

    private func sleep(_ duration: Duration) async -> Bool {
        do { try await clock.sleep(for: duration) } catch { return false }
        return !Task.isCancelled
    }
}
