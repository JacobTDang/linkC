import Foundation

/// The color role a TUI glyph or line is drawn in. The app maps each role to one `Theme` color.
public enum TUITone: Equatable, Sendable {
    /// Coral: needs you.
    case attention
    /// Amber: at work, or held by a usage limit.
    case working
    /// Green: a live terminal.
    case ok
    /// Red: an error or a failed exit.
    case error
    /// Dim text: idle, starting, ended.
    case dim
    /// Secondary text: a plain terminal's `$`.
    case secondary
}

/// A status as the TUI shell draws it: one glyph in one tone.
public struct TUIStatus: Equatable, Sendable {
    public let glyph: String
    public let tone: TUITone

    public init(_ glyph: String, _ tone: TUITone) {
        self.glyph = glyph
        self.tone = tone
    }

    public static let needsYou = TUIStatus("◉", .attention)
    public static let working = TUIStatus("●", .working)
    public static let idle = TUIStatus("○", .dim)
    public static let starting = TUIStatus("◌", .dim)
    public static let limited = TUIStatus("⊘", .working)
    public static let error = TUIStatus("×", .error)
    public static let running = TUIStatus("●", .ok)
    /// A plain terminal's own mark in the tree and the tabs.
    public static let shell = TUIStatus("$", .secondary)

    /// What VoiceOver says for the glyph.
    public var words: String {
        switch self {
        case .needsYou: return "needs you"
        case .working: return "working"
        case .idle: return "idle"
        case .starting: return "starting"
        case .limited: return "rate limited"
        case .error: return "error"
        case .running: return "running"
        case .shell: return "terminal"
        default: return glyph
        }
    }
}

/// Which glyph each state of a session, terminal, card or task draws as.
public enum TUIGlyph {
    /// A live session, by its row status's tone and its state. `limited`: its error is a usage limit.
    public static func session(state: SessionState, tone: SessionRowStatus.Tone, limited: Bool) -> TUIStatus {
        switch tone {
        case .attention: return .needsYou
        case .error: return limited ? .limited : .error
        case .working: return .working
        case .quiet: return state == .starting ? .starting : .idle
        }
    }

    /// A plain terminal: green while it runs, red after a failed exit (or one with no code), dim after a
    /// clean exit.
    public static func terminal(_ state: ShellState) -> TUIStatus {
        switch state {
        case .running: return .running
        case .exited(let code): return code == 0 ? .idle : .error
        }
    }

    /// A terminal in the tree: a running one with an agent in it reads as that agent, by what the agent
    /// reports (green while it reports nothing); any other shows its `$`.
    public static func terminal(_ row: ShellRow) -> TUIStatus {
        guard row.runningAgent != nil else { return .shell }
        switch row.agentActivity?.state {
        case .waiting: return .needsYou
        case .working: return .working
        case .idle: return .idle
        case nil: return .running
        }
    }

    /// The words beside an ended terminal's glyph; none while it runs.
    public static func terminalNote(_ state: ShellState) -> String {
        switch state {
        case .running: return ""
        case .exited(0): return "exited"
        case .exited(let code?): return "exit \(code)"
        case .exited(nil): return "killed"
        }
    }

    /// An agent card, by its look.
    public static func card(_ look: AgentCardLook) -> TUIStatus {
        if look.tint == .error { return .error }
        if look.needsYou { return .needsYou }
        if look.isWorking { return .working }
        if look.glyph == "◌" { return .starting }
        return .idle
    }

    /// A delegated task, by its state. A report waits on the delegator, so it wants you.
    public static func task(_ state: TaskState) -> TUIStatus {
        switch state {
        case .gating, .queued, .delivered: return .starting
        case .started: return .working
        case .reported: return .needsYou
        case .done, .cancelled: return .idle
        case .failed, .expired: return .error
        }
    }

    /// A section header's open and closed marks.
    public static let expanded = "▾"
    public static let collapsed = "▸"

    /// Solid braille, one dot missing as it turns: the thin `⠋⠙⠹` set reads as a smudge at panel size.
    public static let spinnerFrames = ["⣾", "⣽", "⣻", "⢿", "⡿", "⣟", "⣯", "⣷"]
    /// What a mod says is running, such as a job on another machine: dots that rise through the cell, so it does not
    /// read as a session at work.
    public static let runningFrames = ["⣿", "⠿", "⠛", "⠉", "⣀", "⣤", "⣶"]
    /// How long each spinner frame shows.
    public static let spinnerInterval: TimeInterval = 0.12
}
