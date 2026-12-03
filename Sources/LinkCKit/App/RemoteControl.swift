import Foundation

/// A key linkC presses to answer Remote Control's dialog or to close its status panel.
public enum RemoteControlKey: Equatable, Sendable {
    case enter, escape, up, down
    /// A digit, which selects the option numbered with it.
    case number(Int)

    /// What the terminal sends for the key.
    public var sequence: String {
        switch self {
        case .enter: "\r"
        case .escape: "\u{1b}"
        case .up: "\u{1b}[A"
        case .down: "\u{1b}[B"
        case .number(let digit): String(digit)
        }
    }
}

/// How turning Remote Control on went for one session.
public enum RemoteControlOutcome: Equatable, Sendable {
    case connected
    /// Its footer already said `/rc active`, so nothing was typed.
    case alreadyConnected
    case failed(String)
    /// Not finished when the answer had to be given; linkC goes on with it.
    case inProgress

    public var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }

    /// The result as a report line carries it.
    public var text: String {
        switch self {
        case .connected: "connected"
        case .alreadyConnected: "already connected"
        case .failed(let reason): "failed: \(reason)"
        case .inProgress: "still in progress; linkC keeps working on it and tells you if it fails"
        }
    }
}

extension RemoteControlScreen.Dialog {
    /// The keys that choose "Enable Remote Control", or nil when the screen does not say enough to choose
    /// them safely. Enter on the highlighted Enable option; else its number, which selects it at once; else
    /// the arrow keys from the highlighted option, then Enter. Never Enter without knowing which option
    /// is highlighted: it could be "Never mind".
    public var keysToEnable: [RemoteControlKey]? {
        if highlightedIndex == enableIndex { return [.enter] }
        if let enableNumber { return [.number(enableNumber)] }
        guard let highlightedIndex else { return nil }
        let steps = enableIndex - highlightedIndex
        return Array(repeating: steps < 0 ? .up : .down, count: abs(steps)) + [.enter]
    }
}

/// What linkC decides about turning on Claude Code's Remote Control in the sessions it runs, apart from
/// the terminals themselves: the name, the command, the sessions, the report. `RemoteControlRun` is one
/// session's run, and `AppCoordinator+RemoteControl.swift` drives the runs.
public enum RemoteControl {
    /// How long a session may stay busy before linkC gives up on typing into it: the wait an opening
    /// prompt gets.
    public static let idleBound = AppCoordinator.pasteNegotiationTimeout
    /// How long linkC watches a session's screen for the outcome after typing the command or answering its dialog.
    public static let watchBound: TimeInterval = 20
    /// How long the dialog must have been on screen before it is answered: its options are inactive for a
    /// moment after the terminal gets focus, and a key pressed then is ignored.
    public static let dialogSettle: TimeInterval = 1
    /// How long after answering the dialog the screen is read again to see whether it took.
    public static let answerSettle: TimeInterval = 2
    /// How many times the dialog is answered before linkC says it did not take.
    public static let dialogAnswers = 2
    /// How long a failure that was already on screen before the command was typed is taken for an old one.
    public static let staleFailureGrace: TimeInterval = 5
    /// How long linkC holds a request open before it answers with what is known, so the answer lands
    /// inside `answerTimeout`.
    public static let answerWithin: TimeInterval = 25
    /// How long the tool waits for linkC's answer.
    public static let answerTimeout: TimeInterval = 30

    /// The name a session shows on the other device: its project, then its title when it has one. The
    /// name is typed on one line, so a title that spans lines or pads itself is kept to one.
    public static func name(cwd: String, title: String?) -> String {
        let last = URL(fileURLWithPath: cwd).lastPathComponent
        let project = last.isEmpty ? cwd : last
        let words = (title ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words.isEmpty ? project : "\(project) · \(words)"
    }

    public static func command(named name: String) -> String {
        "/remote-control \(name)"
    }

    /// The sessions the tool turns Remote Control on in: the running Claude Code ones, whoever opened them.
    public static func targets(among sessions: [Session]) -> [Session] {
        sessions.filter { $0.agentKind == .claude && $0.state != .ended }
    }

    /// The lines the tool returns: how many sessions there were, then each session's result.
    public static func report(_ results: [(name: String, outcome: RemoteControlOutcome)]) -> String {
        guard !results.isEmpty else { return "No Claude Code session is open in linkC." }
        let count = results.count == 1 ? "1 Claude Code session is" : "\(results.count) Claude Code sessions are"
        return (["\(count) open in linkC."] + results.map { "\($0.name): \($0.outcome.text)" }).joined(separator: "\n")
    }

    /// A wait as a report says it: seconds, or minutes from two on.
    static func durationText(_ seconds: TimeInterval) -> String {
        seconds >= 120 ? "\(Int(seconds / 60)) minutes" : "\(Int(seconds)) s"
    }
}

/// One session's run: waiting for it to be idle, typing the command, answering the dialog and watching
/// its screen for the outcome. Pure: the caller reads the screen and the session's state, hands them to
/// `advance`, and does what it answers.
public struct RemoteControlRun: Equatable, Sendable {
    public enum Action: Equatable, Sendable {
        case none
        /// Type this line into the session and submit it.
        case type(String)
        /// Press these keys, each on its own.
        case press([RemoteControlKey])
    }

    public let name: String
    /// How the run ended; nil while it goes on.
    public private(set) var outcome: RemoteControlOutcome?

    private let startedAt: Date
    /// The failure the screen showed when the run began, which the command's own result can be mistaken for.
    private let staleFailure: String?
    private var typedAt: Date?
    private var dialogSeenAt: Date?
    private var lastAnswerAt: Date?
    private var answers = 0

    /// `baseline` is what the session's screen showed when the run began.
    public init(name: String, startedAt: Date, baseline: RemoteControlScreen.Reading) {
        self.name = name
        self.startedAt = startedAt
        if case .failed(let reason) = baseline { staleFailure = reason } else { staleFailure = nil }
    }

    /// Ends the run with a failure the caller found: its session ended, or the keys never reached it.
    public mutating func fail(_ reason: String) {
        if outcome == nil { outcome = .failed(reason) }
    }

    /// Takes one look at the session: what its screen reads as, and whether it may be typed into now (idle,
    /// with paste negotiated and settled). Answers what to do about it.
    public mutating func advance(reading: RemoteControlScreen.Reading, isReadyToType: Bool, now: Date) -> Action {
        guard outcome == nil else { return .none }
        guard let typedAt else { return wait(reading: reading, isReadyToType: isReadyToType, now: now) }
        return watch(since: typedAt, reading: reading, now: now)
    }

    private mutating func wait(reading: RemoteControlScreen.Reading, isReadyToType: Bool, now: Date) -> Action {
        switch reading {
        case .connected, .statusPanel:
            outcome = .alreadyConnected
            return .none
        case .dialog:
            // A dialog is the session waiting for its user: never typed into.
            break
        case .failed, .nothing:
            if isReadyToType {
                typedAt = now
                return .type(RemoteControl.command(named: name))
            }
        }
        if now.timeIntervalSince(startedAt) > RemoteControl.idleBound {
            outcome = .failed("still busy after \(RemoteControl.durationText(RemoteControl.idleBound))")
        }
        return .none
    }

    private mutating func watch(since typedAt: Date, reading: RemoteControlScreen.Reading, now: Date) -> Action {
        if case .dialog = reading {} else { dialogSeenAt = nil }
        switch reading {
        case .connected:
            outcome = .connected
        case .failed(let reason):
            // Still the failure an earlier attempt left, a moment after typing: the command has not shown its result yet.
            if reason == staleFailure, now.timeIntervalSince(typedAt) <= RemoteControl.staleFailureGrace { return .none }
            outcome = .failed(reason)
        case .statusPanel:
            // The session was connected after all, with its footer hidden: the panel waits for a key.
            outcome = .alreadyConnected
            return .press([.escape])
        case .dialog(let dialog):
            return answer(dialog, now: now)
        case .nothing:
            let last = max(typedAt, lastAnswerAt ?? typedAt)
            if now.timeIntervalSince(last) > RemoteControl.watchBound {
                outcome = .failed("no sign of Remote Control within \(RemoteControl.durationText(RemoteControl.watchBound))")
            }
        }
        return .none
    }

    private mutating func answer(_ dialog: RemoteControlScreen.Dialog, now: Date) -> Action {
        let seenAt = dialogSeenAt ?? now
        dialogSeenAt = seenAt
        guard now.timeIntervalSince(seenAt) >= RemoteControl.dialogSettle else { return .none }
        if let lastAnswerAt, now.timeIntervalSince(lastAnswerAt) < RemoteControl.answerSettle { return .none }
        guard answers < RemoteControl.dialogAnswers else {
            outcome = .failed("the Remote Control dialog did not take the answer")
            return .none
        }
        guard let keys = dialog.keysToEnable else {
            outcome = .failed("the Remote Control dialog is on screen but linkC cannot tell which option is highlighted")
            return .none
        }
        answers += 1
        lastAnswerAt = now
        return .press(keys)
    }
}
