import Foundation

/// How a session's conversation stands among those of its agent and folder, for an agent linkC can only tell to
/// continue the folder's newest one (`codex resume --last`).
public enum FolderConversation: Equatable, Sendable {
    /// It opened a new conversation and nothing is known to have been said in it, so none may exist yet. A turn read
    /// off the screen is not enough: Codex shows a turn's status row while its tool servers start.
    case unspoken
    /// Its conversation is the newest: it continued that one, or something was said in its own new one.
    case newest
    /// The user picked one from the agent's own list, and linkC does not know which.
    case picked
    /// Another session of the agent was open in the folder beside it, and either may hold the newest now.
    case shared

    public init(openedAs mode: LaunchMode) {
        switch mode {
        case .new: self = .unspoken
        case .continueLast: self = .newest
        case .resume: self = .picked
        }
    }
}

/// Whether a session's agent can be stopped and started again on the conversation it has open. Pure: every input is
/// a value. Where linkC knows the agent might not come back to that very conversation, a restart is unavailable and
/// says why; what it cannot know of an agent that continues the folder's newest one, `label(for:)` says.
public enum SessionRestart: Equatable, Sendable {
    case available
    /// Possible, and it cuts something off: done only once the user has said so.
    case interrupts(Interruption)
    /// Not possible, for the reason given, which follows "Can't restart: ".
    case unavailable(String)
    /// Nothing for linkC to restart: a plain terminal, or an agent the user started in one. The menu leaves it out.
    case notOffered

    public enum Interruption: Equatable, Sendable {
        case turn, question, subagents

        /// What the user agrees to.
        public var action: String {
            switch self {
            case .turn: "Stop the running turn and restart"
            case .question: "Drop the open question and restart"
            case .subagents: "Stop its subagents and restart"
            }
        }

        var reason: String {
            switch self {
            case .turn: "its turn is still running"
            case .question: "it is asking something"
            case .subagents: "its subagents are still running"
            }
        }
    }

    /// The menu's words. An agent reopened by id comes back to its own conversation. The others continue the folder's
    /// newest one, which `/new` or `/resume` inside the agent, or a run of it outside linkC, can have changed without
    /// linkC seeing it, so for them the words promise that and no more.
    public static func label(for agent: AgentKind) -> String {
        RelaunchPlan.reopensById.contains(agent)
            ? "Restart, keep conversation" : "Restart on \(agent.shortName)'s newest conversation here"
    }

    /// - Parameters:
    ///   - sessions: every live session, `session` included.
    ///   - launchedAs: the agent linkC started in the session's terminal.
    ///   - conversationSaved: false when the agent is known to have written nothing of the conversation yet.
    ///   - justTyped: linkC typed into the session so recently that its turn may not show yet.
    static func decide(
        _ session: Session, among sessions: [Session], launchedAs: AgentKind, isRestarting: Bool,
        conversationSaved: Bool, runningSubagents: Int, justTyped: Bool
    ) -> SessionRestart {
        guard session.state != .ended else { return .unavailable("the session has ended") }
        guard !session.adoptedTerminal, session.agentKind != .shell else { return .notOffered }
        guard !isRestarting else { return .unavailable("it is restarting now") }
        guard session.agentKind == launchedAs else {
            return .unavailable("\(session.agentKind.shortName) is running inside its \(launchedAs.shortName)")
        }
        if let reason = conversationRisk(session, among: sessions.filter { $0.id != session.id && $0.state != .ended },
                                         saved: conversationSaved) {
            return .unavailable(reason)
        }
        if session.state == .waitingPermission { return .interrupts(.question) }
        if session.state == .working || justTyped { return .interrupts(.turn) }
        return runningSubagents > 0 ? .interrupts(.subagents) : .available
    }

    /// Why a new process might not open the conversation `session` has open; nil when it surely would.
    private static func conversationRisk(_ session: Session, among others: [Session], saved: Bool) -> String? {
        let agent = session.agentKind.shortName
        let nothingSaid = "nothing has been said in it yet"
        if RelaunchPlan.reopensById.contains(session.agentKind) {
            guard let id = session.claudeSessionId, !id.isEmpty else { return "linkC does not know its conversation's id yet" }
            guard !others.contains(where: { $0.agentKind == session.agentKind && $0.claudeSessionId == id }) else {
                return "another session has the same conversation open"
            }
            return saved ? nil : nothingSaid
        }
        if session.agentKind == .kilo || session.agentKind == .crush {
            return "linkC cannot reopen a \(agent) conversation"
        }
        // The others continue whichever of the folder's conversations is newest, with no way to name one.
        guard !others.contains(where: { $0.agentKind == session.agentKind && $0.cwd == session.cwd }) else {
            return "another \(agent) session is open in this folder, and \(agent) can only continue the newest"
        }
        switch session.folderConversation {
        case .newest: return nil
        case .unspoken: return nothingSaid
        case .picked: return "its conversation came from \(agent)'s own list, and linkC does not know which it is"
        case .shared: return "another \(agent) session was open in this folder, and its conversation may be the newest"
        }
    }
}
