import AVFoundation
import Foundation
import LinkCKit
import Speech

/// The real dictation engine: the microphone through `AVAudioEngine` into an on-device `SFSpeechRecognizer`. It is
/// only wiring. What is typed and when is `DictationController`'s, the order and display of the recognizer's
/// results is `RecognitionMux`'s, the rules for levels and pauses are `LevelMeter`'s and `PauseDetector`'s, and
/// the tap is `AudioTap`'s, so the tests stand in a fake engine for this one.
///
/// A recognizer settles its words only when its audio ends. This ends the audio at each pause in the speech
/// and starts the next stretch on a fresh request, so each stretch comes back as a `final` while the user is
/// still talking.
///
/// Every block a system framework calls back on its own thread is formed in a function that belongs to no actor
/// (or is `@Sendable`), never inline in a main-actor method: such a block would inherit the main actor, and
/// Swift 6 traps when it runs elsewhere.
@MainActor
final class SpeechDictationEngine: DictationEngine {
    /// How long `stop()` waits for the last results before it gives up on them.
    private static let stopDeadline: Duration = .seconds(2)

    /// `kAFAssistantErrorDomain` code 1110: the recognizer heard no speech in a stretch. The normal end of one that
    /// ran in silence, not a failure.
    private static let noSpeech = (domain: "kAFAssistantErrorDomain", code: 1110)

    @MainActor private final class Run {
        let recognizer: SFSpeechRecognizer
        let audio = AVAudioEngine()
        let onEvent: @MainActor (DictationEvent) -> Void
        var request = SFSpeechAudioBufferRecognitionRequest()
        /// The tasks still running, by number: one is dropped as soon as it has finished.
        var tasks: [Int: SFSpeechRecognitionTask] = [:]
        var mux = RecognitionMux()
        var pause = PauseDetector()
        var stopping = false
        /// Whether the engine has already been restarted after the input device changed.
        var restarted = false
        var deadline: Task<Void, Never>?
        /// Hears the microphone changing under the engine, as when AirPods connect.
        var inputChange: (any NSObjectProtocol)?

        init(recognizer: SFSpeechRecognizer, onEvent: @escaping @MainActor (DictationEvent) -> Void) {
            self.recognizer = recognizer
            self.onEvent = onEvent
        }
    }

    /// What the recognizer's error says, as plain values that can cross to the main actor.
    private struct RecognitionFailure: Sendable {
        let domain: String
        let code: Int
        let reason: String
    }

    private var run: Run?

    // MARK: - DictationEngine

    func requestAuthorization() async throws -> DictationAuthorization {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: break
        case .notDetermined:
            try Self.requireUsageDescription("NSMicrophoneUsageDescription")
            guard await AVCaptureDevice.requestAccess(for: .audio) else { return .denied(.microphone) }
        default: return .denied(.microphone)
        }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: break
        case .notDetermined:
            try Self.requireUsageDescription("NSSpeechRecognitionUsageDescription")
            guard await Self.askForSpeechRecognition() == .authorized else { return .denied(.speechRecognition) }
        default: return .denied(.speechRecognition)
        }
        return .granted
    }

    /// The speech prompt. The framework answers on its own queue, so the block is `@Sendable` and made outside the
    /// main actor: formed inline here it would inherit the main actor and trap when called back.
    private nonisolated static func askForSpeechRecognition() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { @Sendable status in continuation.resume(returning: status) }
        }
    }

    func start(_ onEvent: @escaping @MainActor (DictationEvent) -> Void) throws {
        guard run == nil else { throw DictationError.engine("it is already listening") }
        // The language the user prefers, not the region the Mac is set to.
        guard let language = Locale.preferredLanguages.first else {
            throw DictationError.engine("no preferred language is set in System Settings")
        }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)) else {
            throw DictationError.engine("speech recognition does not support \(language)")
        }
        guard recognizer.supportsOnDeviceRecognition else { throw DictationError.onDeviceUnavailable(locale: language) }
        guard recognizer.isAvailable else { throw DictationError.engine("the speech recognizer is not available right now") }

        let run = Run(recognizer: recognizer, onEvent: onEvent)
        try installTap(in: run)
        // Everything is in place before the engine starts: a change of input right as the microphone opens
        // (AirPods switching to the headset profile) is exactly when it fires.
        run.inputChange = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: run.audio, queue: .main
        ) { @Sendable [weak self] _ in
            MainActor.assumeIsolated { self?.inputChanged(run) }
        }
        self.run = run
        beginTask(in: run)
        do {
            run.audio.prepare()
            try run.audio.start()
        } catch {
            release(run)
            throw DictationError.engine(error.localizedDescription)
        }
    }

    func stop() {
        guard let run, !run.stopping else { return }
        run.stopping = true
        run.mux.stop()
        run.audio.inputNode.removeTap(onBus: 0)
        run.audio.stop()
        run.request.endAudio()
        run.deadline = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.stopDeadline)
            } catch {
                return // finished before the deadline
            }
            self?.deadlineReached(run)
        }
    }

    // MARK: - Listening

    /// Taps the microphone, after checking it gives audio the recognizer can be fed.
    private func installTap(in run: Run) throws {
        let input = run.audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.engine("there is no microphone input") }
        guard format.commonFormat == .pcmFormatFloat32 else {
            throw DictationError.engine("the microphone's audio format is not one dictation reads")
        }
        AudioTap.install(on: input, format: format) { [weak self] buffer in self?.hear(buffer, in: run) }
    }

    /// Gives the next buffer to the newest request, reports its level, and cuts the audio at a pause.
    private func hear(_ buffer: AVAudioPCMBuffer, in run: Run) {
        guard self.run === run, !run.stopping else { return }
        run.request.append(buffer)
        let rms = Self.rms(of: buffer)
        run.onEvent(.level(rms))
        if run.pause.feed(rms: rms, at: ProcessInfo.processInfo.systemUptime) { cut(run) }
    }

    /// Ends the audio of the current request, which then settles, and starts the next one.
    private func cut(_ run: Run) {
        run.request.endAudio()
        beginTask(in: run)
    }

    /// A new request and task, which the audio goes to from now on.
    private func beginTask(in run: Run) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        run.request = request
        let number = run.mux.begin()
        run.tasks[number] = run.recognizer.recognitionTask(with: request, resultHandler: Self.resultHandler(for: number, in: run, of: self))
    }

    /// The recognizer's result block. It runs on the recognizer's queue, so it is made here and not inline in a
    /// main-actor method, and hands plain values to the main actor.
    private nonisolated static func resultHandler(for number: Int, in run: Run, of engine: SpeechDictationEngine)
        -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void {
        return { @Sendable [weak engine] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { error -> RecognitionFailure in
                let nsError = error as NSError
                return RecognitionFailure(domain: nsError.domain, code: nsError.code, reason: error.localizedDescription)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    engine?.receive(text: text, isFinal: isFinal, failure: failure, task: number, in: run)
                }
            }
        }
    }

    private func receive(text: String?, isFinal: Bool, failure: RecognitionFailure?, task number: Int, in run: Run) {
        guard self.run === run else { return }
        if let failure {
            guard run.tasks[number] != nil else {
                NSLog("linkC: dictation: ignoring an error from task %d, which had already finished: %@ %d", number, failure.domain, failure.code)
                return
            }
            guard (failure.domain, failure.code) == Self.noSpeech else { return giveUp(run, reason: failure.reason) }
            NSLog("linkC: dictation: task %d heard no speech (%@ %d), which is a normal end", number, failure.domain, failure.code)
            run.tasks[number] = nil
            apply(run.mux.silent(task: number), in: run)
        } else if let text {
            if isFinal {
                run.tasks[number] = nil
                apply(run.mux.final(text, task: number), in: run)
            } else {
                apply(run.mux.partial(text, task: number), in: run)
            }
        }
    }

    /// Sends on what the mux released, then keeps listening or ends, as the mux says.
    private func apply(_ outputs: [RecognitionMux.Output], in run: Run) {
        for output in outputs {
            switch output {
            case .partial(let text): run.onEvent(.partial(text))
            case .final(let text): run.onEvent(.final(text))
            }
        }
        if run.mux.isSettled {
            finish(run)
        } else if run.mux.needsTask {
            // The user may still be talking.
            beginTask(in: run)
        }
    }

    /// The input device changed (AirPods switching to the headset profile when the microphone starts, say), and
    /// the engine stopped itself. Restart it once. The new input may have another format, and a request takes
    /// one, so the words so far settle on the old request and the audio goes to a new one. A second change in the
    /// same dictation, or a restart that fails, ends it loudly.
    private func inputChanged(_ run: Run) {
        guard self.run === run, !run.stopping else { return }
        guard !run.restarted else {
            return giveUp(run, reason: "the microphone changed again; press \(DictationShortcut.label) to dictate again")
        }
        run.restarted = true
        NSLog("linkC: dictation: the audio input changed; restarting the engine")
        run.audio.inputNode.removeTap(onBus: 0)
        do {
            try installTap(in: run)
            run.audio.prepare()
            try run.audio.start()
        } catch {
            return giveUp(run, reason: "the microphone changed and could not be restarted: \(error.localizedDescription)")
        }
        cut(run)
    }

    // MARK: - Ending

    /// Every task has released its words.
    private func finish(_ run: Run) {
        guard self.run === run else { return }
        release(run)
        run.onEvent(.ended)
    }

    /// The recognizer did not settle in time. With nothing unsettled that is only logged; with words
    /// unsettled it is an error, and the words are typed as heard.
    private func deadlineReached(_ run: Run) {
        guard self.run === run else { return }
        NSLog("linkC: dictation: the recognizer did not settle within %@ of stopping", String(describing: Self.stopDeadline))
        if run.mux.unsettledWords.isEmpty {
            finish(run)
        } else {
            giveUp(run, reason: "the recognizer did not settle your last words in time")
        }
    }

    /// Ends the dictation with an error. Words the recognizer had heard but not settled are not dropped: they go
    /// with the failure, in the order they were spoken, and the controller types them and says what happened.
    private func giveUp(_ run: Run, reason: String) {
        guard self.run === run else { return }
        let unsettled = run.mux.abandon()
        release(run)
        run.onEvent(.failed(reason, unsettled: unsettled))
    }

    /// Lets go of the microphone and the recognizer. After this the run's results are ignored.
    private func release(_ run: Run) {
        self.run = nil
        run.deadline?.cancel()
        if let inputChange = run.inputChange { NotificationCenter.default.removeObserver(inputChange) }
        if !run.stopping { run.audio.inputNode.removeTap(onBus: 0) }
        run.audio.stop()
        run.tasks.values.forEach { $0.cancel() }
        run.tasks = [:]
    }

    // MARK: - Helpers

    /// The root-mean-square level of the buffer's first channel, 0 to 1.
    private static func rms(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let samples = channels[0]
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
        return (sum / Float(buffer.frameLength)).squareRoot()
    }

    /// macOS ends a process that asks for a permission its Info.plist gives no reason for, so a build that has none
    /// says so instead (a bare `swift run`; `build-app.sh` writes the keys).
    private static func requireUsageDescription(_ key: String) throws {
        guard Bundle.main.object(forInfoDictionaryKey: key) != nil else {
            throw DictationError.engine("this build has no \(key) in its Info.plist, so macOS cannot ask for permission; run the app that build-app.sh makes")
        }
    }
}
