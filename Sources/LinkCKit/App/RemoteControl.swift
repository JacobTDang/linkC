import Foundation

/// A key linkC presses to answer Remote Control's dialog or to close its status panel.
public enum RemoteControlKey: Equatable, Sendable {
    case enter, escape, down
    /// A digit, which selects the option numbered with it.
    case number(Int)

    /// What the terminal sends for the key.
    public var sequence: String {
        switch self {
        case .enter: "\r"
        case .escape: "\u{1b}"
        case .down: "\u{1b}[B"
        case .number(let digit): String(digit)
        }
    }
}

/// How turning Remote Control on went for one session.
public enum RemoteControlOutcome: Equatable, Sendable {
    case connected
    /// It was connected before the run began: its screen said so and nothing was typed, or the typed command opened
    /// the panel a connected session shows, which was then closed.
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
    /// them safely. Enter on the highlighted Enable option; else its number, which selects it at once. Never
    /// Enter after other keys: with no digit to press, arrows and Enter sent together would answer whatever the
    /// pointer lands on, which could be "Never mind".
    public var keysToEnable: [RemoteControlKey]? {
        if highlightedIndex == enableIndex { return [.enter] }
        return enableNumber.map { [.number($0)] }
    }
}

extension RemoteControlScreen.StatusPanel {
    /// The keys that take the panel toward leaving it through "Continue": Enter when the pointer is on Continue,
    /// else the moves down to it, with the screen read again before Enter. Nil when no item shows the pointer.
    /// Never Enter anywhere else: the first item is "Disconnect this session".
    public var keysToContinue: [RemoteControlKey]? {
        guard let highlightedIndex, highlightedIndex <= continueIndex else { return nil }
        if highlightedIndex == continueIndex { return [.enter] }
        return Array(repeating: .down, count: continueIndex - highlightedIndex)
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
    /// How long the dialog must have been on screen before it is answered: its options ignore keys for a
    /// quarter of a second after it opens, and a key pressed then is lost.
    public static let dialogSettle: TimeInterval = 1
    /// How long after a key press in the dialog or the panel the screen is read again to see whether it took.
    public static let answerSettle: TimeInterval = 2
    /// How many times the dialog is answered before linkC says it did not take.
    public static let dialogAnswers = 2
    /// How long a failure that was already on screen before the command was typed is taken for an old one.
    public static let staleFailureGrace: TimeInterval = 5
    /// How long linkC holds a request open before it answers with what is known: the wait of the handoff tool,
    /// which leaves `answerTimeout` ten seconds for a sweep that runs late.
    public static let answerWithin: TimeInterval = 20
    /// How long the tool waits for linkC's answer.
    public static let answerTimeout: TimeInterval = 30
    /// How long after the user's last key a session counts as theirs, whatever its screen shows.
    public static let userQuiet: TimeInterval = 10
    /// Why a run ends when its session is gone, closed by the user or ended on its own.
    public static let sessionClosed = "session closed"

    /// The name a session shows on the other device: its project, then its title when it has one. The name
    /// is pasted into a composer on one line, so a title that spans lines or pads itself is kept to one, and
    /// no control character reaches the terminal: an escape in a title could end the paste and run as keys.
    public static func name(cwd: String, title: String?) -> String {
        let last = URL(fileURLWithPath: cwd).lastPathComponent
        let project = oneLine(last.isEmpty ? cwd : last)
        let words = oneLine(title ?? "")
        return words.isEmpty ? project : "\(project) · \(words)"
    }

    /// `text` with its control characters dropped, its line breaks turned into spaces, and each run of
    /// white space made one space.
    private static func oneLine(_ text: String) -> String {
        let kept = text.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
            guard scalar.properties.generalCategory == .control else { return scalar }
            return scalar.properties.isWhitespace ? " " : nil
        }
        return String(String.UnicodeScalarView(kept)).split(whereSeparator: \.isWhitespace).joined(separator: " ")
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

/// What the user has typed into one session, to tell their draft from an empty prompt. The prompt holds a draft of
/// theirs from the first key they press until Enter or Control-C. A key pressed while the agent starts or asks for
/// permission answers the agent, and is no draft.
public struct UserTyping: Equatable, Sendable {
    /// When the user last pressed a key in the session.
    public private(set) var lastKeysAt: Date?
    public private(set) var hasUnsentText = false

    public init() {}

    /// Takes the bytes one key press or paste sent. Enter alone sends the prompt and Control-C clears it; any
    /// other keys leave something in it: text, a paste, a line break, or a history recall.
    public mutating func record(_ keys: ArraySlice<UInt8>, at date: Date, answersTheAgent: Bool = false) {
        lastKeysAt = date
        guard !answersTheAgent else { return }
        hasUnsentText = !(keys.elementsEqual([0x0D]) || keys.elementsEqual([0x03]))
    }

    /// Whether the last key was within `RemoteControl.userQuiet` of `now`.
    public func isTyping(at now: Date) -> Bool {
        lastKeysAt.map { now.timeIntervalSince($0) < RemoteControl.userQuiet } ?? false
    }
}

/// One session's run: waiting for it to be idle, typing the command, answering the dialog and watching
/// its screen for the outcome. Pure: the caller reads the screen and the session's state, hands them to
/// `advance`, and does what it answers.
public struct RemoteControlRun: Equatable, Sendable {
    /// What keeps an idle session from being typed into, which the wait for it ends by naming.
    public enum Blocker: Equatable, Sendable {
        /// The user's unsent text is in the prompt: the command would be appended to it and sent with it.
        case unsentText
        /// A menu or dialog is open: it would take the command's keys.
        case menu

        /// What stands in the way of an idle session, from what its bottom shows and what the user typed. A
        /// prompt seen empty holds no draft; text in it is the user's draft only if they typed since they last sent
        /// one, since the dimmed example an empty box shows looks the same in the rows.
        public init?(input: RemoteControlScreen.Input, typing: UserTyping) {
            switch input {
            case .menu:
                self = .menu
            case .empty:
                return nil
            case .text, .unrecognized:
                guard typing.hasUnsentText else { return nil }
                self = .unsentText
            }
        }

        var reason: String {
            switch self {
            case .unsentText: "unsent text in its prompt"
            case .menu: "a menu is open in it"
            }
        }
    }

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
    private var panelClosing: PanelClosing?

    /// The panel `/remote-control` opened on a connected session, being closed by Escape and, if that fails,
    /// by moving to Continue and pressing Enter.
    private struct PanelClosing: Equatable, Sendable {
        /// How the run ends once the panel is gone: connected before the run began, unless the panel said it was not.
        let ending: RemoteControlOutcome
        var lastKeyAt: Date
        var moves = 0
        var enters = 0
    }

    /// Whether the command is typed and the result is not in: the screen is being read for it, and nothing else
    /// may be typed into the session meanwhile.
    public var isWatching: Bool { typedAt != nil && outcome == nil }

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

    /// Takes one look at the session: what its screen reads as, whether it may be typed into now (idle, with
    /// paste negotiated and settled), and what keeps an idle one from it, if anything. Answers what to do about it.
    public mutating func advance(reading: RemoteControlScreen.Reading, isReadyToType: Bool, blockedBy: Blocker? = nil, now: Date) -> Action {
        guard outcome == nil else { return .none }
        guard let typedAt else { return wait(reading: reading, isReadyToType: isReadyToType, blockedBy: blockedBy, now: now) }
        return watch(since: typedAt, reading: reading, now: now)
    }

    private mutating func wait(reading: RemoteControlScreen.Reading, isReadyToType: Bool, blockedBy: Blocker?, now: Date) -> Action {
        switch reading {
        case .connected:
            outcome = .alreadyConnected
            return .none
        case .statusPanel(let panel):
            // A panel the user opened is theirs: nothing is pressed in it.
            outcome = panel.failure.map { .failed($0) } ?? .alreadyConnected
            return .none
        case .dialog:
            // A dialog is the session waiting for its user: never typed into.
            break
        case .failed, .nothing, .connecting:
            if isReadyToType && blockedBy == nil {
                typedAt = now
                return .type(RemoteControl.command(named: name))
            }
        }
        if now.timeIntervalSince(startedAt) > RemoteControl.idleBound {
            outcome = .failed(blockedBy?.reason ?? "still busy after \(RemoteControl.durationText(RemoteControl.idleBound))")
        }
        return .none
    }

    private mutating func watch(since typedAt: Date, reading: RemoteControlScreen.Reading, now: Date) -> Action {
        if let panelClosing { return keepClosing(panelClosing, reading: reading, now: now) }
        if case .dialog = reading {} else { dialogSeenAt = nil }
        switch reading {
        case .connected:
            outcome = .connected
        case .failed(let reason):
            // Still the failure an earlier attempt left, a moment after typing: the command has not shown its result yet.
            if reason == staleFailure, now.timeIntervalSince(typedAt) <= RemoteControl.staleFailureGrace { return .none }
            outcome = .failed(reason)
        case .statusPanel(let panel):
            // The command found the session connected and opened the panel: it is closed with Escape.
            panelClosing = PanelClosing(ending: panel.failure.map { .failed($0) } ?? .alreadyConnected, lastKeyAt: now)
            return .press([.escape])
        case .dialog(let dialog):
            return answer(dialog, now: now)
        case .nothing, .connecting:
            let last = max(typedAt, lastAnswerAt ?? typedAt)
            if now.timeIntervalSince(last) > RemoteControl.watchBound {
                let wait = RemoteControl.durationText(RemoteControl.watchBound)
                outcome = .failed(reading == .connecting ? "still connecting after \(wait)" : "no sign of Remote Control within \(wait)")
            }
        }
        return .none
    }

    /// Escape went first. A panel still open after the settle time is left through Continue, one step at a time:
    /// the pointer is moved down to it, the screen is read, and only then is Enter pressed.
    private mutating func keepClosing(_ closing: PanelClosing, reading: RemoteControlScreen.Reading, now: Date) -> Action {
        guard case .statusPanel(let panel) = reading else {
            panelClosing = nil
            if case .failed(let reason) = reading, reason != staleFailure {
                outcome = .failed(reason)
            } else {
                outcome = closing.ending
            }
            return .none
        }
        guard now.timeIntervalSince(closing.lastKeyAt) >= RemoteControl.answerSettle else { return .none }
        guard let keys = panel.keysToContinue else {
            outcome = .failed("the Remote Control panel is still open and linkC cannot tell which item is highlighted")
            return .none
        }
        var next = closing
        next.lastKeyAt = now
        if keys == [.enter] {
            next.enters += 1
        } else {
            next.moves += 1
        }
        guard next.enters <= 1, next.moves <= 1 else {
            outcome = .failed("the Remote Control panel would not close")
            return .none
        }
        panelClosing = next
        return .press(keys)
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
