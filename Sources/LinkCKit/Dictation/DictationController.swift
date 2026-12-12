import Foundation
import Observation

/// ⌥Q dictation: listens through an engine and types what was said into the focused prompt. Stopped with ⌥Q, it
/// then submits the prompt, so the message goes to the agent; stopped with Esc, it leaves the words to edit.
/// It never submits a dictation that typed nothing, lost words it could not type, or ended any other way.
///
/// A terminal cannot un-type text and a recognizer revises what it has heard, so only settled words are typed:
/// each final result as it arrives, and on stop whatever was still being revised. In-progress words are shown
/// at the prompt as marked text and in the hint bar. Everything that goes wrong reaches `surface`.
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
    /// The words still being revised: previewed, not yet typed.
    public private(set) var transcript = ""
    /// The waveform's columns, `LevelMeter.width` block characters, newest last.
    public private(set) var waveform = LevelMeter().text

    @ObservationIgnored private let engine: any DictationEngine
    @ObservationIgnored private let sink: any DictationTextSink
    @ObservationIgnored private let surface: @MainActor (String) -> Void
    @ObservationIgnored private let hasKeyWindow: @MainActor () async -> Bool
    @ObservationIgnored private let clock: @MainActor () -> TimeInterval
    @ObservationIgnored private var meter = LevelMeter()
    /// Bumped by every start and every cancel, so a permission answer that arrives late knows it is stale.
    @ObservationIgnored private var attempt = 0
    @ObservationIgnored private var starting: Task<Void, Never>?
    /// Whether this dictation was stopped with ⌥Q, so its words are sent once they are all typed.
    @ObservationIgnored private var sendsOnEnd = false
    /// Whether this dictation has typed anything, and whether any of its words failed to type.
    @ObservationIgnored private var typedAny = false
    @ObservationIgnored private var lostWords = false

    /// `surface` shows a message in the hint bar. `hasKeyWindow` says whether linkC has a key window, waiting a moment
    /// for one that is on its way back: once permission comes back and it has none, the system's prompt took the
    /// keyboard and nothing can stop a microphone that starts now, so dictation does not start. `clock` is
    /// steady seconds, for the waveform's pace.
    public init(engine: any DictationEngine, sink: any DictationTextSink,
                surface: @escaping @MainActor (String) -> Void,
                hasKeyWindow: @escaping @MainActor () async -> Bool,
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
        case .listening: stop(sending: true)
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
            let keyed = await hasKeyWindow()
            guard attempt == mine, state == .requesting else { return }
            guard keyed else {
                state = .idle
                surface("Dictation didn't start: linkC lost focus to the permission prompt. Press \(DictationShortcut.label) again.")
                return
            }
            transcript = ""
            meter.reset()
            waveform = meter.text
            sendsOnEnd = false
            typedAny = false
            lostWords = false
            // Listening before the engine starts, so an event it sends from inside `start` is not dropped.
            state = .listening
            do {
                try engine.start { [weak self] event in self?.handle(event) }
            } catch {
                state = .idle
                sink.showPreview("")
                surface(Self.message(for: error))
            }
        }
    }

    private func stop(sending: Bool = false) {
        state = .stopping
        sendsOnEnd = sending
        engine.stop()
    }

    private func handle(_ event: DictationEvent) {
        guard state == .listening || state == .stopping else { return }
        switch event {
        case .level(let rms):
            if meter.feed(rms: rms, at: clock()) { waveform = meter.text }
        case .partial(let text):
            transcript = text
            sink.showPreview(text)
        case .final(let text):
            transcript = ""
            sink.showPreview("")
            type(text)
        case .ended:
            let alone = state == .listening
            finish()
            if alone {
                surface(DictationError.engine("the speech engine stopped on its own").message())
            } else if sendsOnEnd, typedAny, !lostWords {
                send()
            }
        case .failed(let reason, let unsettled):
            // The words the engine had heard are typed as they stood, and the failure, which comes last and so
            // stays, names them and says whether they went in.
            let words = (unsettled.isEmpty ? [transcript] : unsettled)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let typed = finish(typing: words)
            surface(Self.failureMessage(reason, unsettled: words, typed: typed))
        }
    }

    /// The end of a dictation: `words`, by default whatever was still being revised, are typed in order, and
    /// everything blanks. Returns whether all of them went in.
    @discardableResult
    private func finish(typing words: [String]? = nil) -> Bool {
        let rest = words ?? [transcript]
        transcript = ""
        sink.showPreview("")
        meter.reset()
        waveform = meter.text
        state = .idle
        var allTyped = true
        for text in rest where !type(text) { allTyped = false }
        return allTyped
    }

    /// Types `text` as the next segment, ending in one space so the next words, or the next dictation into the
    /// same prompt, never join it. Returns false, after surfacing why, when it could not be typed; nothing to
    /// type counts as typed.
    @discardableResult
    private func type(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return true }
        do {
            try sink.insert(words + " ")
            typedAny = true
            return true
        } catch let error as DictationError {
            surface(error.message(heard: words))
        } catch {
            surface(DictationError.engine(error.localizedDescription).message(heard: words))
        }
        lostWords = true
        return false
    }

    /// Submits the prompt the words went into, surfacing why when it cannot.
    private func send() {
        do {
            try sink.submit()
        } catch {
            surface(Self.message(for: error))
        }
    }

    /// An engine failure, with the words it had not settled when there are any, and whether they were typed.
    private static func failureMessage(_ reason: String, unsettled words: [String], typed: Bool) -> String {
        let failure = DictationError.engine(reason).message()
        guard !words.isEmpty else { return failure }
        let heard = "“" + words.joined(separator: " ") + "”"
        let stop = failure.hasSuffix(".") ? "" : "."
        return failure + stop + (typed ? " The last words were typed as heard, unsettled: \(heard)." : " Unsettled words: \(heard).")
    }

    private static func message(for error: any Error) -> String {
        if let error = error as? DictationError { return error.message() }
        return DictationError.engine(error.localizedDescription).message()
    }
}
