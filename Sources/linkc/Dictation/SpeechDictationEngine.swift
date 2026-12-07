import AVFoundation
import Foundation
import LinkCKit
import Speech

/// The real dictation engine: the microphone through `AVAudioEngine` into an on-device `SFSpeechRecognizer`. It is
/// only wiring. What is typed and when is `DictationController`'s, and the rules for levels and pauses are
/// `LevelMeter`'s and `PauseDetector`'s, so the tests stand in a fake engine for this one.
///
/// A recognizer settles its words only when its audio ends. This ends the audio at each pause in the speech
/// and starts the next stretch on a fresh request, so each stretch comes back as a `final` while the user is
/// still talking.
@MainActor
final class SpeechDictationEngine: DictationEngine {
    /// How long `stop()` waits for the last results before it ends anyway.
    private static let stopDeadline: Duration = .seconds(2)

    /// `kAFAssistantErrorDomain` code 1110: the recognizer heard no speech in a stretch. The normal end of one that
    /// ran in silence, not a failure.
    private static let noSpeech = (domain: "kAFAssistantErrorDomain", code: 1110)

    @MainActor private final class Run {
        let recognizer: SFSpeechRecognizer
        let audio = AVAudioEngine()
        let onEvent: @MainActor (DictationEvent) -> Void
        var request = SFSpeechAudioBufferRecognitionRequest()
        var tasks: [SFSpeechRecognitionTask] = []
        /// The tasks that have not yet delivered a final result or an error.
        var live: Set<Int> = []
        /// The number of the newest task. Audio goes to its request.
        var newest = 0
        var pause = PauseDetector()
        var stopping = false
        var deadline: Task<Void, Never>?
        /// Hears the microphone changing under the engine, as when AirPods connect.
        var inputChange: (any NSObjectProtocol)?

        init(recognizer: SFSpeechRecognizer, onEvent: @escaping @MainActor (DictationEvent) -> Void) {
            self.recognizer = recognizer
            self.onEvent = onEvent
        }
    }

    /// A microphone buffer on its way from the audio thread to the main actor.
    private struct HeardBuffer: @unchecked Sendable { let buffer: AVAudioPCMBuffer }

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
            let status = await withCheckedContinuation { (continuation: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus, Never>) in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            guard status == .authorized else { return .denied(.speechRecognition) }
        default: return .denied(.speechRecognition)
        }
        return .granted
    }

    func start(_ onEvent: @escaping @MainActor (DictationEvent) -> Void) throws {
        guard run == nil else { throw DictationError.engine("it is already listening") }
        let locale = Locale.current
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw DictationError.engine("speech recognition does not support \(locale.identifier)")
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw DictationError.onDeviceUnavailable(locale: locale.identifier)
        }
        guard recognizer.isAvailable else { throw DictationError.engine("the speech recognizer is not available right now") }

        let run = Run(recognizer: recognizer, onEvent: onEvent)
        let input = run.audio.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.engine("there is no microphone input") }
        guard format.commonFormat == .pcmFormatFloat32 else {
            throw DictationError.engine("the microphone's audio format is not one dictation reads")
        }
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak self] buffer, _ in
            let heard = HeardBuffer(buffer: buffer)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.hear(heard.buffer, in: run) } }
        }
        do {
            run.audio.prepare()
            try run.audio.start()
        } catch {
            input.removeTap(onBus: 0)
            throw DictationError.engine(error.localizedDescription)
        }
        // The engine stops by itself when the input device changes and says nothing else: end the dictation loudly.
        run.inputChange = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: run.audio, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.fail(run, "the microphone changed; press \(DictationShortcut.label) to dictate again") }
        }
        self.run = run
        beginTask(in: run)
    }

    func stop() {
        guard let run, !run.stopping else { return }
        run.stopping = true
        run.audio.inputNode.removeTap(onBus: 0)
        run.audio.stop()
        run.request.endAudio()
        run.deadline = Task { [weak self] in
            do {
                try await Task.sleep(for: Self.stopDeadline)
            } catch {
                return // finished before the deadline
            }
            self?.finish(run)
        }
    }

    // MARK: - Listening

    /// Gives the next buffer to the newest request, reports its level, and cuts the audio at a pause.
    private func hear(_ buffer: AVAudioPCMBuffer, in run: Run) {
        guard self.run === run, !run.stopping else { return }
        run.request.append(buffer)
        let rms = Self.rms(of: buffer)
        run.onEvent(.level(rms))
        if run.pause.feed(rms: rms, at: ProcessInfo.processInfo.systemUptime) {
            run.request.endAudio()
            beginTask(in: run)
        }
    }

    /// A new request and task, which the audio goes to from now on.
    private func beginTask(in run: Run) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        run.request = request
        run.newest += 1
        let number = run.newest
        run.live.insert(number)
        run.tasks.append(run.recognizer.recognitionTask(with: request) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let failure = error.map { error -> RecognitionFailure in
                let nsError = error as NSError
                return RecognitionFailure(domain: nsError.domain, code: nsError.code, reason: error.localizedDescription)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.receive(text: text, isFinal: isFinal, failure: failure, task: number, in: run) }
            }
        })
    }

    private func receive(text: String?, isFinal: Bool, failure: RecognitionFailure?, task number: Int, in run: Run) {
        guard self.run === run else { return }
        if let failure {
            guard (failure.domain, failure.code) == Self.noSpeech else { return fail(run, failure.reason) }
            taskEnded(number, in: run)
        } else if let text {
            if isFinal {
                run.onEvent(.final(text))
                taskEnded(number, in: run)
            } else if number == run.newest {
                // A stretch that was cut is settling: only its final result is of use now.
                run.onEvent(.partial(text))
            }
        }
    }

    /// A task has nothing more to say. The newest one ending while listening starts another, since the user
    /// may still be talking; while stopping, the last one ending is the end.
    private func taskEnded(_ number: Int, in run: Run) {
        run.live.remove(number)
        if run.stopping {
            if run.live.isEmpty { finish(run) }
        } else if number == run.newest {
            beginTask(in: run)
        }
    }

    // MARK: - Ending

    private func finish(_ run: Run) {
        guard self.run === run else { return }
        release(run)
        run.onEvent(.ended)
    }

    private func fail(_ run: Run, _ reason: String) {
        guard self.run === run else { return }
        release(run)
        run.onEvent(.failed(reason))
    }

    /// Lets go of the microphone and the recognizer. After this the run's results are ignored.
    private func release(_ run: Run) {
        self.run = nil
        run.deadline?.cancel()
        if let inputChange = run.inputChange { NotificationCenter.default.removeObserver(inputChange) }
        if !run.stopping { run.audio.inputNode.removeTap(onBus: 0) }
        run.audio.stop()
        run.tasks.forEach { $0.cancel() }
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
