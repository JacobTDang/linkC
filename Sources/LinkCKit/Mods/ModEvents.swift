import Foundation

/// The events a mod can listen for with `$.events.on(name, fn)`.
public enum ModEventName: String, CaseIterable, Sendable {
    case sessionStarted = "session.started"
    case sessionEnded = "session.ended"
    case sessionWorking = "session.working"
    case sessionIdle = "session.idle"
    case sessionWaiting = "session.waiting"
    case limitHit = "limit.hit"
    case limitCleared = "limit.cleared"
    case projectSelected = "project.selected"
    /// Named so a mod can listen for them, but nothing sends them yet: tasks reach mods with the agent bridge.
    case taskDelegated = "task.delegated"
    case taskDone = "task.done"
}

/// One thing that happened, as a plain snapshot: `payload` is JSON, never a live object.
public struct ModEvent: Equatable, Sendable {
    public let name: ModEventName
    /// The project it happened in, canonical. A repo mod hears only the events of its own project; a user
    /// mod hears them all, and the ones with no project.
    public let project: String?
    /// For a session linkC started in a git worktree, the project it works for: that project's mods hear of it too.
    public let home: String?
    public let payload: JSONValue

    public init(name: ModEventName, project: String?, home: String? = nil, payload: JSONValue) {
        self.name = name
        self.project = project
        self.home = home
        self.payload = payload
    }
}

/// Builds the events from what linkC's own state reports.
public enum ModEvents {
    /// The event a session change is, or nil when it is not news to a mod. The state buckets are the
    /// sidebar's: a session works, waits for you (a permission, an idle prompt, a finished turn, an error)
    /// or idles, and moving within a bucket says nothing. A session ends once, whether its state or its
    /// removal says so first.
    public static func session(_ session: Session, change: SessionChange) -> ModEvent? {
        let name: ModEventName
        switch change {
        case .created:
            name = .sessionStarted
        case .removed:
            guard session.state != .ended else { return nil }
            name = .sessionEnded
        case .state(let old):
            guard session.state != old else { return nil }
            if session.state == .ended {
                name = .sessionEnded
            } else {
                guard session.state.bucket != old.bucket else { return nil }
                switch session.state.bucket {
                case .active: name = .sessionWorking
                case .needsYou: name = .sessionWaiting
                case .idle: name = .sessionIdle
                }
            }
        }
        var payload: [String: JSONValue] = [
            "id": .string(session.id), "agent": .string(session.agentKind.rawValue),
            "title": .string(session.title), "project": .string(session.cwd),
        ]
        if [.sessionWorking, .sessionIdle, .sessionWaiting].contains(name) {
            payload["since"] = .string(iso(session.stateChangedAt))
        }
        return ModEvent(name: name, project: session.cwd, home: session.origin?.homeProject, payload: .object(payload))
    }

    public static func projectSelected(_ path: String) -> ModEvent {
        let project = ProjectPath.canonical(path)
        return ModEvent(name: .projectSelected, project: project, payload: .object(["path": .string(project)]))
    }

    static func limit(_ name: ModEventName, agent: AgentKind, pool: String?, project: String, resetsAt: Date) -> ModEvent {
        ModEvent(name: name, project: project, payload: .object([
            "agent": .string(agent.rawValue), "window": pool.map(JSONValue.string) ?? .null, "resetsAt": .string(iso(resetsAt)),
        ]))
    }

    /// ISO 8601 in UTC, to the second: what a script's `new Date(...)` reads.
    static func iso(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day().timeZone(separator: .omitted).time(includingFractionalSeconds: false)
            .dateSeparator(.dash).timeSeparator(.colon))
    }
}

/// Which usage limits are live, so `limit.hit` is said when one starts and `limit.cleared` when its
/// time comes. A limit is an agent's, in a project, and in one of the agent's quota pools when it has them.
public struct ModLimitTracker: Sendable {
    private struct Key: Hashable, Sendable {
        let agent: AgentKind
        let pool: String?
        let project: String
    }

    private var live: [Key: Date] = [:]

    public init() {}

    /// `limit.hit` for a limit not live yet. One that is already live is not news: it only moves its end
    /// later, never sooner.
    public mutating func hit(agent: AgentKind, pool: String?, project: String, resetsAt: Date) -> ModEvent? {
        let key = Key(agent: agent, pool: pool, project: project)
        if let known = live[key] {
            live[key] = max(known, resetsAt)
            return nil
        }
        live[key] = resetsAt
        return ModEvents.limit(.limitHit, agent: agent, pool: pool, project: project, resetsAt: resetsAt)
    }

    /// `limit.cleared` for each live limit whose time has come, once each.
    public mutating func cleared(now: Date) -> [ModEvent] {
        let due = live.filter { $0.value <= now }
        for key in due.keys { live[key] = nil }
        return due.sorted { ($0.value, $0.key.project, $0.key.agent.rawValue) < ($1.value, $1.key.project, $1.key.agent.rawValue) }
            .map { ModEvents.limit(.limitCleared, agent: $0.key.agent, pool: $0.key.pool, project: $0.key.project, resetsAt: $0.value) }
    }
}
