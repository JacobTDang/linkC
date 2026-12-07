import Foundation

/// Decides which terminals stand for a session. While an agent runs in a terminal the user opened, that
/// terminal is also a linkC session under the terminal's own id: the linkC MCP lists it and messages it.
/// When the agent exits, the session goes and the terminal is a plain one again. Pure: it reads the
/// terminal rows and the sessions, and says what to change.
public enum TerminalAdoption {
    /// A running terminal that has an agent in it and no session yet.
    public struct Adoption: Equatable, Sendable {
        /// The terminal's id, which the session takes.
        public let id: String
        public let cwd: String
        public let title: String
        public let agent: AgentKind

        public init(id: String, cwd: String, title: String, agent: AgentKind) {
            self.id = id
            self.cwd = cwd
            self.title = title
            self.agent = agent
        }
    }

    /// An adopted session whose terminal now runs another agent.
    public struct Retype: Equatable, Sendable {
        public let id: String
        public let agent: AgentKind

        public init(id: String, agent: AgentKind) {
            self.id = id
            self.agent = agent
        }
    }

    public struct Plan: Equatable, Sendable {
        /// Sessions to create, in the terminals' order.
        public var adopt: [Adoption]
        /// Adopted sessions to move to another agent kind.
        public var retype: [Retype]
        /// Adopted sessions to remove: their terminal runs no agent anymore, has exited, or is gone.
        public var drop: [String]

        public init(adopt: [Adoption] = [], retype: [Retype] = [], drop: [String] = []) {
            self.adopt = adopt
            self.retype = retype
            self.drop = drop
        }
    }

    /// What `shells` and `sessions` call for. A session that is not adopted is never retyped or dropped,
    /// and one with a terminal's id keeps that terminal from being adopted over it.
    public static func reconcile(shells: [ShellRow], sessions: [Session]) -> Plan {
        var plan = Plan()
        let sessionsById = Dictionary(sessions.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shellsById = Dictionary(shells.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for row in shells where sessionsById[row.id] == nil {
            guard let agent = agent(of: row) else { continue }
            plan.adopt.append(Adoption(id: row.id, cwd: row.cwd, title: row.title, agent: agent))
        }
        for session in sessions where session.adoptedTerminal {
            guard let row = shellsById[session.id], let agent = agent(of: row) else {
                plan.drop.append(session.id)
                continue
            }
            if session.agentKind != agent { plan.retype.append(Retype(id: session.id, agent: agent)) }
        }
        return plan
    }

    /// The terminals the UI lists as terminals: all but those an adopted session stands for. That row and tab are the
    /// session's, so listing the terminal too would show one terminal twice.
    public static func visible(shells: [ShellRow], sessions: [Session]) -> [ShellRow] {
        let adopted = Set(sessions.filter(\.adoptedTerminal).map(\.id))
        return shells.filter { !adopted.contains($0.id) }
    }

    /// The agent a terminal runs, if one does: not the shell itself, and none once the terminal has exited.
    private static func agent(of row: ShellRow) -> AgentKind? {
        guard let agent = row.runningAgent, agent != .shell else { return nil }
        return agent
    }
}

/// What an adopted Claude's session reads as. A Claude the user started by hand carries no linkC hooks,
/// so its state comes from the status it keeps itself (`ClaudeActivityReader`).
public enum AdoptedClaudeState {
    /// The state for `activity`, given the `current` one. Busy is working, and a dialog or prompt waiting
    /// on the user is a permission wait. Idle ends a turn that was running (`finished`) and otherwise
    /// leaves a state that already reads as idle; a session that has not run a turn yet is `ready`. With
    /// no activity, Claude reports nothing, and the state stays. An ended session stays ended when busy.
    public static func state(for activity: TerminalAgentActivity?, current: SessionState) -> SessionState {
        guard let activity else { return current }
        switch activity.state {
        case .working:
            // A busy reading from `.error` means the agent recovered.
            return current == .ended ? current : .working
        case .waiting: return .waitingPermission
        case .idle:
            switch current {
            case .working, .waitingPermission: return .finished
            case .starting: return .ready
            case .ready, .waitingIdle, .finished, .error, .ended: return current
            }
        }
    }
}
