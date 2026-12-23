import Foundation

/// A session as `$.session.list()` hands it to a mod: plain data, never a live object.
public struct ModSessionSnapshot: Equatable, Sendable {
    /// The sidebar's buckets (what `ModEvents` says), and `ended` for a session that has.
    public enum State: String, Sendable {
        case working, waiting, idle, ended
    }

    public let id: String
    public let agent: String
    public let title: String
    /// The session's project folder, canonical.
    public let project: String
    public let state: State
    /// ISO 8601 in UTC: when the session last changed state.
    public let since: String
    /// linkC started the session to carry a delegated task.
    public let worker: Bool
    /// What it is for: the user's label, else what linkC started it as; nil when it has neither.
    public let role: SessionRole?
    /// The session that delegated the work linkC started it for. It stays when the task has ended. nil when none is
    /// known, or the mod may not see it.
    public let parent: String?
    /// The project it works for from a git worktree: that project's own mods see it too.
    let homeProject: String?
    /// The subagents it runs now; nil when linkC cannot tell for this session, which is not the same as none.
    public let subagents: [SessionSubagent]?
    /// The delegated task it holds, and the session that delegated it.
    public let task: Task?

    /// A task delegated through linkC that a session is carrying out.
    public struct Task: Equatable, Sendable {
        public let id: String
        /// The first line of its brief.
        public let title: String
        public let state: String
        /// ISO 8601 in UTC: when it started, or was delivered.
        public let since: String
        public let fromAgent: String
        /// The session that delegated it; nil when none is known, or the mod may not see it.
        public let fromSessionId: String?

        public init(id: String, title: String, state: String, since: String, fromAgent: String, fromSessionId: String?) {
            self.id = id
            self.title = title
            self.state = state
            self.since = since
            self.fromAgent = fromAgent
            self.fromSessionId = fromSessionId
        }

        init(_ record: TaskRecord) {
            let line = record.prompt.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty }
            self.init(id: record.id, title: String((line ?? "Task \(record.shortId)").prefix(200)), state: record.state.rawValue,
                      since: ModEvents.iso(record.startedAt ?? record.deliveredAt ?? record.createdAt),
                      fromAgent: record.fromAgent.rawValue, fromSessionId: record.fromSessionId)
        }

        var json: JSONValue {
            .object(["id": .string(id), "title": .string(title), "state": .string(state), "since": .string(since),
                     "from": .object(["agent": .string(fromAgent), "sessionId": .string(orNull: fromSessionId)])])
        }
    }

    public init(id: String, agent: String, title: String, project: String, state: State, since: String,
                worker: Bool = false, role: SessionRole? = nil, parent: String? = nil, homeProject: String? = nil,
                subagents: [SessionSubagent]? = nil, task: Task? = nil) {
        self.id = id
        self.agent = agent
        self.title = title
        self.project = project
        self.state = state
        self.since = since
        self.worker = worker
        self.role = role
        self.parent = parent
        self.homeProject = homeProject
        self.subagents = subagents
        self.task = task
    }

    /// Every session with what it is for, what it runs and what it was given. `tasks` reads a project's delegated tasks.
    public static func list(
        _ sessions: [Session], tasks: (_ project: String) -> [TaskRecord], subagents: (Session) -> [SessionSubagent]?,
        role: (Session) -> SessionRole? = { SessionRole.of($0, label: nil) }
    ) -> [ModSessionSnapshot] {
        let live = sessions.filter { $0.state != .ended }
        let byProject = Dictionary(uniqueKeysWithValues: Set(live.map(\.cwd)).map { ($0, tasks($0)) })
        return sessions.map { session in
            guard session.state != .ended else { return ModSessionSnapshot(session, role: role(session)) }
            return ModSessionSnapshot(session, role: role(session), subagents: subagents(session),
                                      task: SessionTitles.heldTask(for: session, in: byProject[session.cwd] ?? []))
        }
    }

    /// The snapshot for a mod that sees only the sessions in `ids`: a delegator outside them keeps its agent, not its id.
    func scoped(to ids: Set<String>) -> ModSessionSnapshot {
        func seen(_ session: String?) -> String? { session.flatMap { ids.contains($0) ? $0 : nil } }
        return ModSessionSnapshot(id: id, agent: agent, title: title, project: project, state: state, since: since, worker: worker,
                                  role: role, parent: seen(parent), homeProject: homeProject, subagents: subagents,
                                  task: task.map { Task(id: $0.id, title: $0.title, state: $0.state, since: $0.since,
                                                        fromAgent: $0.fromAgent, fromSessionId: seen($0.fromSessionId)) })
    }

    public init(_ session: Session, role: SessionRole? = nil, subagents: [SessionSubagent]? = nil, task: TaskRecord? = nil) {
        let state: State
        if session.state == .ended {
            state = .ended
        } else {
            switch session.state.bucket {
            case .active: state = .working
            case .needsYou: state = .waiting
            case .idle: state = .idle
            }
        }
        self.init(
            id: session.id, agent: session.agentKind.rawValue, title: session.title, project: session.cwd, state: state,
            since: ModEvents.iso(session.stateChangedAt), worker: session.isWorker, role: role,
            parent: session.origin?.parentSessionId, homeProject: session.origin?.homeProject, subagents: subagents, task: task.map(Task.init))
    }

    var json: JSONValue {
        .object([
            "id": .string(id), "agent": .string(agent), "title": .string(title), "project": .string(project),
            "state": .string(state.rawValue), "since": .string(since), "worker": .bool(worker),
            "role": .string(orNull: role?.rawValue), "parent": .string(orNull: parent),
            "subagents": subagents.map { .array($0.map(\.json)) } ?? .null, "task": task?.json ?? .null,
        ])
    }
}

private extension JSONValue {
    static func string(orNull text: String?) -> JSONValue { text.map(JSONValue.string) ?? .null }
}

extension SessionSubagent {
    var json: JSONValue {
        .object([
            "id": .string(id), "name": .string(orNull: name), "title": .string(String(title.prefix(200))), "type": .string(orNull: type),
            "step": .string(orNull: step.map { String($0.prefix(200)) }), "since": .string(ModEvents.iso(startedAt)),
            "activeAt": .string(orNull: activeAt.map(ModEvents.iso)),
        ])
    }
}

/// A badge a mod put on a session's row in the project tree with `$.session.label`. It belongs to the mod:
/// it goes away when the mod is turned off, reloaded, fails or is declined.
public struct ModSessionLabel: Equatable, Sendable {
    /// The most labels a row shows; the rest are counted as `+n`.
    public static let rowLimit = 2

    public let mod: ModID
    public let badge: ModBadge

    public init(mod: ModID, badge: ModBadge) {
        self.mod = mod
        self.badge = badge
    }

    /// What a row shows of `labels`: the first `rowLimit`, and how many more there are.
    public static func shown(_ labels: [ModSessionLabel]) -> (visible: [ModSessionLabel], more: Int) {
        (Array(labels.prefix(rowLimit)), max(0, labels.count - rowLimit))
    }
}

/// How a mod's `$.session.send` reaches a session: the way a peer's `linkc_send_message` does, as a note
/// queued in the project's inbox for that one session, which linkC pastes into it and submits when it is
/// idle.
public enum ModSessionDelivery {
    /// The most characters of one message from a mod: a message pasted into an agent is for a sentence or
    /// a paragraph, and a path to a file for more.
    public static let textLimit = 4_000

    /// Queues `text`, from `mod`, for `session`. The note says whose it is: `[Peer Note from mod progress]`.
    @discardableResult
    public static func send(_ text: String, to session: Session, from mod: ModID, inbox: InboxStore) throws -> PendingMessage {
        try inbox.enqueue(
            from: session.agentKind, to: session.agentKind, kind: .peerNote, toSessionId: session.id, body: text, fromMod: mod.name)
    }
}
