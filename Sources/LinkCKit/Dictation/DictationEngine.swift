import Foundation

/// What the user has to allow before dictation can listen.
public enum DictationPermission: String, Equatable, Sendable {
    case microphone = "Microphone"
    case speechRecognition = "Speech Recognition"
}

/// The answer to asking for those permissions.
public enum DictationAuthorization: Equatable, Sendable {
    case granted
    /// The first permission that is off, whether it was refused just now or before.
    case denied(DictationPermission)
}

/// What an engine tells the controller while it listens. After `ended` or `failed` it says nothing more.
public enum DictationEvent: Equatable, Sendable {
    /// A buffer's level, root-mean-square from 0 to 1 where 1 is full scale.
    case level(Float)
    /// What has been heard of the current stretch of speech, revised with every result: the whole
    /// stretch so far, not what is new since the last one.
    case partial(String)
    /// The same stretch settled; it will not be revised. The next result starts a new stretch.
    case final(String)
    /// The engine stopped, as `stop()` asked: any final result has been sent first.
    case ended
    /// The engine gave up and has released the microphone. `unsettled` is what it had heard and not settled, in the
    /// order it was spoken, so the words are not lost with it.
    case failed(String, unsettled: [String] = [])
}

/// Where the words come from: a microphone and a recognizer. `SpeechDictationEngine` is the real one; tests use
/// a fake that emits the events themselves.
@MainActor
public protocol DictationEngine: AnyObject {
    /// Asks for what listening needs, prompting for it the first time. Throws when the answer cannot be had at
    /// all, as in a build that cannot ask.
    func requestAuthorization() async throws -> DictationAuthorization

    /// Starts listening and sends events to `onEvent` on the main actor. Throws when it cannot start, and says
    /// why: it never falls back to a recognizer that sends audio off the Mac.
    func start(_ onEvent: @escaping @MainActor (DictationEvent) -> Void) throws

    /// Stops listening. Sends any final result, then `ended`.
    func stop()
}

/// Where settled words go: the focused session's prompt.
@MainActor
public protocol DictationTextSink: AnyObject {
    /// Puts `text` into the prompt without submitting it. Throws `DictationError.noTarget` when nothing is
    /// focused and `DictationError.targetEnded` when what was focused has no process left.
    func insert(_ text: String) throws
    /// Shows or clears provisional recognition at the prompt without sending it to the child.
    func showPreview(_ text: String)
    /// Submits the prompt, after everything `insert` put in it. Throws as `insert` does.
    func submit() throws
}

public extension DictationTextSink {
    func showPreview(_ text: String) {}
}

/// Why dictation could not listen or type, in words for the hint bar.
public enum DictationError: Error, Equatable, Sendable {
    case permissionDenied(DictationPermission)
    /// The recognizer for this locale needs the network, and dictation will not send audio off the Mac.
    case onDeviceUnavailable(locale: String)
    case noTarget
    case targetEnded
    case engine(String)

    /// The hint bar's line. `heard` is text that could not be typed, so it is not lost with the error.
    public func message(heard: String? = nil) -> String {
        let heardNote = heard.map { " Heard: “\($0)”" } ?? ""
        switch self {
        case .permissionDenied(let permission):
            return "Dictation needs \(permission.rawValue) access. Turn it on for linkC in System Settings › Privacy & Security › \(permission.rawValue)."
        case .onDeviceUnavailable(let locale):
            return "On-device speech recognition isn't available for \(locale), and dictation never sends audio off this Mac."
        case .noTarget:
            return "Nothing is focused to dictate into: open a session or terminal." + heardNote
        case .targetEnded:
            return "The terminal you were dictating into has ended." + heardNote
        case .engine(let reason):
            return "Dictation failed: \(reason)" + heardNote
        }
    }
}
