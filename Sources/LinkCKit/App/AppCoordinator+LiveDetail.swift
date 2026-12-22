import Foundation

extension AppCoordinator {
    /// The reader of each agent whose own files say something about a live session, over the
    /// user's own files under `home`.
    static func liveReaders(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [AgentKind: any SessionLiveReader] {
        [
            .codex: CodexRolloutReader(),
            .opencode: OpenCodeLiveReader(home: home),
            // Grok is Cursor's CLI with a folder of its own: the same chat store and transcripts.
            .cursor: CursorSessionReader(),
            .grok: CursorSessionReader(),
            .agy: AgySessionReader(),
        ]
    }

    /// What `session`'s agent reports first-hand about it, for its row in `projects.json`. Claude's
    /// comes from what linkC already holds for it; every other agent's from the last read of its files.
    func liveDetail(for session: Session) -> SessionLiveDetail {
        switch session.agentKind {
        case .claude:
            // The step and subagents from its transcript, as the hooks keep it read.
            return SessionLiveDetail(contextPercent: sessionStatuses.status(for: session.id)?.contextPercent,
                                     step: usageTracker?.sessionActivity(session.id),
                                     subagents: usageTracker?.sessionSubagentSteps(session.id, now: now()) ?? [],
                                     subagentRuns: usageTracker?.sessionSubagentRuns(session.id, now: now()))
        default:
            return liveDetails.detail(for: session.id)?.fresh(at: now()) ?? SessionLiveDetail()
        }
    }

    /// Asks for a read of every live session's own files, off the main actor; it lands for a later publish.
    func refreshLiveDetails(_ sessions: [Session]) {
        liveDetails.refresh(sessions.map { session in
            LiveDetailSampler.Session(
                id: session.id, agent: session.agentKind, cwd: ProjectPath.canonical(session.cwd),
                agentSessionId: session.claudeSessionId,
                pid: terminals.session(id: session.id).map(\.processId).flatMap { $0 > 0 ? $0 : nil })
        })
    }

    /// Test seam: wait for the read of the sessions' own files that runs now.
    func settleLiveDetailsForTests() async {
        await liveDetails.settle()
    }
}

extension AppCoordinator {
    /// The subagents `session` runs now; nil for an agent whose files don't say, and before they were read.
    public func subagentRuns(of session: Session) -> [SessionSubagent]? { liveDetail(for: session).subagentRuns }

    /// How full the session's context window is, 0–100, as its agent last reported it; nil for a session
    /// linkC does not hold or whose agent has not said.
    public func contextPercent(ofSession id: String) -> Int? {
        guard let session = store.session(id: id) else { return nil }
        return liveDetail(for: session).contextPercent
    }
}
