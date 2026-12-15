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

    public init(id: String, agent: String, title: String, project: String, state: State, since: String) {
        self.id = id
        self.agent = agent
        self.title = title
        self.project = project
        self.state = state
        self.since = since
    }

    public init(_ session: Session) {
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
            since: ModEvents.iso(session.stateChangedAt))
    }

    var json: JSONValue {
        .object([
            "id": .string(id), "agent": .string(agent), "title": .string(title), "project": .string(project),
            "state": .string(state.rawValue), "since": .string(since),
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
