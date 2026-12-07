import Foundation
import Observation

/// ⌥Q dictation: listens through an engine and types what was said into the focused prompt, never submitting it.
///
/// A terminal cannot un-type text and a recognizer revises what it has heard, so only settled words are typed:
/// each final result as it arrives, and on stop whatever was still being revised. The in-progress words are
/// `transcript`, for the hint bar. Everything that goes wrong reaches `surface`; nothing is dropped quietly.
@MainActor
@Observable
public final class DictationController {
    public enum State: Equatable, Sendable {
        /// Not listening.
        case idle
        /// Waiting on the system's permission prompts.
        case requesting
        /// Hearing the microphone, so the waveform draws.
        case listening
        /// Told the engine to stop and waiting for it to settle the last words.
        case stopping
    }

    public private(set) var state: State = .idle
    /// The words still being revised: shown, not typed.
    public private(set) var transcript = ""
    /// The waveform's columns, `LevelMeter.width` block characters, newest last.
    public private(set) var waveform = LevelMeter().text

    @ObservationIgnored private let engine: any DictationEngine
    @ObservationIgnored private let sink: any DictationTextSink
    @ObservationIgnored private let surface: @MainActor (String) -> Void
    @ObservationIgnored private let hasKeyWindow: @MainActor () -> Bool
    @ObservationIgnored private let clock: @MainActor () -> TimeInterval
    @ObservationIgnored private var meter = LevelMeter()
    /// Bumped by every start and every cancel, so a permission answer that arrives late knows it is stale.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var starting: Task<Void, Never>?

    /// `surface` shows a message in the hint bar. `hasKeyWindow` says whether linkC has a key window: once permission
    /// comes back and it has none, the system's prompt took the keyboard and nothing can stop a microphone that
    /// starts now, so dictation does not start. `clock` is steady seconds, for the waveform's pace.
    public init(engine: any DictationEngine, sink: any DictationTextSink,
                surface: @escaping @MainActor (String) -> Void,
                hasKeyWindow: @escaping @MainActor () -> Bool,
                clock: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.engine = engine
        self.sink = sink
        self.surface = surface
        self.hasKeyWindow = hasKeyWindow
        self.clock = clock
    }

    /// ⌥Q. Starts listening, or stops; while permission is being asked it cancels, and while the engine is
    /// settling the last words it does nothing.
    public func toggle() {
        switch state {
        case .idle: begin()
        case .requesting:
            attempt += 1
            state = .idle
        case .listening: stop()
        case .stopping: break
        }
    }

    /// Esc. Stops a dictation that is listening and returns true, so the key is taken; any other time returns
    /// false and the key goes where it was going.
    public func escape() -> Bool {
        guard state == .listening else { return false }
        stop()
        return true
    }

    /// Stops a dictation that is listening, for when linkC no longer has the keyboard to stop it with.
    public func stopIfListening() {
        if state == .listening { stop() }
    }

    /// Waits for a start that is in flight to land in `listening` or back in `idle`. For tests.
    func waitForStart() async {
        await starting?.value
    }

    private func begin() {
        state = .requesting
        attempt += 1
        let mine = attempt
        starting = Task {
            let authorization: DictationAuthorization
            do {
                authorization = try await engine.requestAuthorization()
            } catch {
                guard attempt == mine else { return }
                state = .idle
                surface(Self.message(for: error))
                return
            }
            guard attempt == mine, state == .requesting else { return }
            if case .denied(let permission) = authorization {
                state = .idle
                surface(DictationError.permissionDenied(permission).message())
                return
            }
            guard hasKeyWindow() else {
                state = .idle
                surface("Dictation didn't start: linkC lost focus to the permission prompt. Press \(DictationShortcut.label) again.")
                return
            }
            transcript = ""
            meter.reset()
            waveform = meter.text
            // Listening before the engine starts, so an event it sends from inside `start` is not dropped.
            state = .listening
            do {
                try engine.start { [weak self] event in self?.handle(event) }
            } catch {
                state = .idle
                surface(Self.message(for: error))
            }
        }
    }

    private func stop() {
        state = .stopping
        engine.stop()
    }

    private func handle(_ event: DictationEvent) {
        guard state == .listening || state == .stopping else { return }
        switch event {
        case .level(let rms):
            if meter.feed(rms: rms, at: clock()) { waveform = meter.text }
        case .partial(let text):
            transcript = text
        case .final(let text):
            transcript = ""
            type(text)
        case .ended:
            let alone = state == .listening
            finish()
            if alone { surface(DictationError.engine("the speech engine stopped on its own").message()) }
        case .failed(let reason):
            // The failure first: if the words heard so far cannot be typed either, that message is the one
            // that stays, since it carries them.
            surface(DictationError.engine(reason).message())
            finish()
        }
    }

    /// The end of a dictation: whatever was still being revised is typed, and everything blanks.
    private func finish() {
        let rest = transcript
        transcript = ""
        meter.reset()
        waveform = meter.text
        state = .idle
        type(rest)
    }

    /// Types `text` as the next segment, ending in one space so the next words, or the next dictation into the
    /// same prompt, never join it.
    private func type(_ text: String) {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        do {
            try sink.insert(words + " ")
        } catch let error as DictationError {
            surface(error.message(heard: words))
        } catch {
            surface(DictationError.engine(error.localizedDescription).message(heard: words))
        }
    }

    private static func message(for error: any Error) -> String {
        if let error = error as? DictationError { return error.message() }
        return DictationError.engine(error.localizedDescription).message()
    }
}
