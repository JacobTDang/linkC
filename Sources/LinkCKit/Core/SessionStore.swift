import Foundation
import Observation

/// Pure state-machine transitions. No side effects — trivially testable.
public enum SessionReducer {
    public static func nextState(current: SessionState, event: HookEventKind) -> SessionState {
        switch event {
        case .sessionStart: return .ready
        case .userPromptSubmit: return .working
        case .notificationPermission: return .waitingPermission
        // The idle-prompt nudge fires about 60 s into any idle prompt. With no turn run yet it is
        // not news, so a ready session stays ready.
        case .notificationIdle: return current == .ready ? .ready : .waitingIdle
        case .stop: return .finished
        case .stopFailure: return .error
        case .sessionEnd: return .ended
        // Questions and plan approvals prompt even under --dangerously-skip-permissions; the
        // tool finishing is what says the prompt was answered. Nothing else is moved, so a late
        // tool event cannot revive a finished turn.
        case .toolFinished: return current == .waitingPermission ? .working : current
        case .permissionRequest: return current
        }
    }

    /// Whether moving from `old` to `new` marks the start of a turn: entering `.working` from any
    /// state other than `.waitingPermission`.
    public static func startsTurn(from old: SessionState, to new: SessionState) -> Bool {
        new == .working && old != .working && old != .waitingPermission
    }

    /// Whether `old` → `new` leaves a turn's requests behind: any move out of `.working`, a
    /// permission prompt included, since the request that raised it was the last one so far.
    public static func endsTurn(from old: SessionState, to new: SessionState) -> Bool {
        old == .working && new != .working
    }

    /// What `Session.underQuestion` becomes on a move from `old` to `new`.
    static func underQuestion(entering new: SessionState, from old: SessionState, was: SessionState?) -> SessionState? {
        guard new == .waitingPermission else { return nil }
        return old == .waitingPermission ? was : old
    }

    /// Apply an event to a session. Returns the updated session and whether it just
    /// *entered* a notifiable state (a transition, not a repeat). Real transitions stamp
    /// `stateChangedAt`; a re-asserted identical state keeps the original clock. One exception:
    /// the idle nudge after a finished turn is a reminder about that turn, not a new event.
    ///
    /// `stillAsking` says the question a `.waitingPermission` session asks is known to be open. The event is
    /// then about the rest of the session: it moves `underQuestion`, and the question stays.
    public static func apply(
        _ event: HookEvent, to session: Session, stillAsking: Bool = false, now: Date = Date()
    ) -> (session: Session, enteredNotifiable: Bool) {
        var s = session
        let old = s.state
        // A subagent's finished tool says nothing about the main turn. Nor does a main-turn one say for sure
        // that a question was answered: it may be a parallel call, and the payload names no question. It is
        // taken as the answer only when nothing better is known (`stillAsking`).
        let subagentTool = event.kind == .toolFinished && event.agentId != nil
        let question = old == .waitingPermission && stillAsking && event.kind != .sessionStart && event.kind != .sessionEnd
        if question {
            if !subagentTool && event.kind != .notificationPermission {
                let under = s.underQuestion ?? .working
                let next = nextState(current: under, event: event.kind)
                if endsTurn(from: under, to: next) { s.turnEndedAt = now }
                s.underQuestion = next
            }
        } else if !subagentTool {
            s.state = nextState(current: old, event: event.kind)
            s.underQuestion = underQuestion(entering: s.state, from: old, was: s.underQuestion)
        }
        // The idle nudge after a finished turn is a reminder about that turn, not a new event:
        // the state moves on, but the turn keeps its clock, so a turn already seen stays seen.
        let nudgeAfterTurn = old == .finished && s.state == .waitingIdle
        if s.state != old && !nudgeAfterTurn { s.stateChangedAt = now }
        if startsTurn(from: old, to: s.state) || (old == .waitingPermission && event.kind == .userPromptSubmit) {
            s.turnStartedAt = now
        }
        if endsTurn(from: old, to: s.state) { s.turnEndedAt = now }
        if let cid = event.claudeSessionId { s.claudeSessionId = cid }
        let entered = s.state.isNotifiable && s.state != old
        return (s, entered)
    }
}

public struct ApplyOutcome: Sendable, Equatable {
    public let session: Session?
    public let shouldConsiderNotifying: Bool
    public init(session: Session?, shouldConsiderNotifying: Bool) {
        self.session = session
        self.shouldConsiderNotifying = shouldConsiderNotifying
    }
}

/// What happened to a session in the store.
public enum SessionChange: Equatable, Sendable {
    case created
    /// Its state moved: the session handed over has the new one, this is the old one.
    case state(from: SessionState)
    case removed
}

/// The single source of truth for the UI. Observable; all access on the main actor.
@MainActor
@Observable
public final class SessionStore {
    public private(set) var sessions: [Session] = []

    /// Told of every session created or removed and every real change of state, with the session as it is
    /// after (as it was, for a removal). The one place that sees all of them: `apply` and `updateState`
    /// are both ways a state moves.
    @ObservationIgnored public var onChange: ((Session, SessionChange) -> Void)?

    public init() {}

    /// Register a linkC session before its tab is launched, or, with `adoptedTerminal`, for a terminal the
    /// user started an agent in: `id` is then that terminal's.
    @discardableResult
    public func create(cwd: String, title: String, id: String = UUID().uuidString, agentKind: AgentKind = .claude,
                       model: String? = nil, modelTier: ModelTier? = nil, effort: ReasoningEffort? = nil,
                       claudeSessionId: String? = nil, isWorker: Bool = false,
                       adoptedTerminal: Bool = false, folderConversation: FolderConversation = .unspoken,
                       origin: SessionOrigin? = nil) -> Session {
        let s = Session(id: id, cwd: cwd, title: title, claudeSessionId: claudeSessionId, agentKind: agentKind,
                        model: model, modelTier: modelTier, effort: effort, isWorker: isWorker,
                        adoptedTerminal: adoptedTerminal, folderConversation: folderConversation, origin: origin)
        sessions.append(s)
        onChange?(s, .created)
        return s
    }

    public func session(id: String) -> Session? { sessions.first { $0.id == id } }

    /// `neverRan` says its agent did not start, so it leaves no conversation behind.
    public func remove(id: String, neverRan: Bool = false) {
        guard let removed = session(id: id) else { return }
        sessions.removeAll { $0.id == id }
        if !neverRan { noteSharedFolder(with: removed) }
        onChange?(removed, .removed)
    }

    /// Drop an adopted session whose agent has left its terminal. Touches nothing else: a launched
    /// session is closed through its own path, so one named here is refused. Returns whether it removed one;
    /// a caller that gets false says so loudly.
    public func removeAdopted(id: String) -> Bool {
        guard let idx = sessions.firstIndex(where: { $0.id == id && $0.adoptedTerminal }) else { return false }
        let removed = sessions.remove(at: idx)
        noteSharedFolder(with: removed)
        return true
    }

    /// `gone` no longer runs its agent in its folder: the conversation it leaves there may be newer than those of
    /// the sessions of the same agent still open beside it.
    private func noteSharedFolder(with gone: Session) {
        for idx in sessions.indices where sessions[idx].id != gone.id && sessions[idx].agentKind == gone.agentKind
            && sessions[idx].cwd == gone.cwd {
            sessions[idx].folderConversation = .shared
        }
    }

    /// The session's agent was started again on the conversation it had open. `model` is what it runs on now; the
    /// tier stays only with the model it stood for.
    func markRestarted(id: String, model: String?) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[idx].model != model { updateModel(id: id, model: model, modelTier: nil) }
        sessions[idx].folderConversation = .newest
    }

    /// Something was said in the session's new conversation, so it exists.
    func noteSpoken(id: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }), sessions[idx].folderConversation == .unspoken else { return }
        sessions[idx].folderConversation = .newest
    }

    /// The agent in an adopted session's terminal was swapped for another: the session carries on under the same id,
    /// title and folder, as a session adopted for the first time would start, with none of the last agent's state,
    /// model or conversation.
    public func retypeAdopted(id: String, to agentKind: AgentKind) {
        guard let idx = sessions.firstIndex(where: { $0.id == id && $0.adoptedTerminal }) else { return }
        let old = sessions[idx]
        sessions[idx] = Session(id: old.id, cwd: old.cwd, title: old.title, agentKind: agentKind, adoptedTerminal: true)
        noteSharedFolder(with: old)
    }

    /// The user typed into this worker: from now on it is theirs, and never closed for them.
    public func adopt(id: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }), sessions[idx].isWorker else { return }
        sessions[idx].isWorker = false
    }

    /// A worker was given another task: it now works for whoever delegated that one.
    func setOrigin(id: String, to origin: SessionOrigin) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }), sessions[idx].origin != origin else { return }
        sessions[idx].origin = origin
    }

    /// Directly update a session's state and record stateChangedAt on real transitions.
    public func updateState(id: String, to newState: SessionState) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        let old = sessions[idx].state
        if old != newState {
            let now = Date()
            sessions[idx].state = newState
            sessions[idx].stateChangedAt = now
            sessions[idx].underQuestion = SessionReducer.underQuestion(
                entering: newState, from: old, was: sessions[idx].underQuestion)
            if SessionReducer.startsTurn(from: old, to: newState) {
                sessions[idx].turnStartedAt = now
            }
            if SessionReducer.endsTurn(from: old, to: newState) {
                sessions[idx].turnEndedAt = now
            }
            onChange?(sessions[idx], .state(from: old))
        }
    }

    /// The question the session asked is answered, or escaped from: it reads as what it was doing behind it.
    /// `idle` says nothing of it runs any more, so a turn that was at work has ended.
    func questionAnswered(id: String, idle: Bool) {
        guard let session = session(id: id), session.state == .waitingPermission else { return }
        let under = session.underQuestion ?? .working
        updateState(id: id, to: idle && under == .working ? .finished : under)
    }

    /// Record what a session is actually running after a hand switch.
    public func updateModel(id: String, model: String?, modelTier: ModelTier?) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].model = model
        sessions[idx].modelTier = modelTier
    }

    /// Record the id of the conversation a session's agent opened, for an agent that names it after the launch.
    public func bindConversation(_ conversationId: String, toSession id: String) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[idx].claudeSessionId = conversationId
    }

    /// Update a session's detected agent kind if it changes dynamically.
    public func updateAgentKind(id: String, to agentKind: AgentKind) {
        guard let idx = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions[idx].agentKind != agentKind {
            let old = sessions[idx]
            sessions[idx].agentKind = agentKind
            noteSharedFolder(with: old)
        }
    }

    /// Apply an incoming hook event. An event carrying a linkC id binds to that session or to
    /// nothing; only an event with no linkC id binds by its Claude session id.
    /// Unknown / external events (no matching session) are ignored. `stillAsking` is asked only about a
    /// session that is waiting on you (`SessionReducer.apply`).
    @discardableResult
    public func apply(_ event: HookEvent, stillAsking: (Session) -> Bool = { _ in false }) -> ApplyOutcome {
        var idx: Int?
        if let lid = event.linkcSessionId {
            // An event addressed to a linkC session belongs to that session alone. When it is
            // already gone — closing removes a session before its own SessionEnd arrives — the
            // event is dropped: falling back to the conversation id would land it on a sibling
            // sharing that conversation and end the wrong session.
            idx = sessions.firstIndex { $0.id == lid }
        } else if let cid = event.claudeSessionId {
            idx = sessions.firstIndex { $0.claudeSessionId == cid }
        }
        guard let i = idx else { return ApplyOutcome(session: nil, shouldConsiderNotifying: false) }
        let old = sessions[i].state
        let asking = old == .waitingPermission && stillAsking(sessions[i])
        let (updated, entered) = SessionReducer.apply(event, to: sessions[i], stillAsking: asking)
        sessions[i] = updated
        if updated.state != old { onChange?(updated, .state(from: old)) }
        return ApplyOutcome(session: updated, shouldConsiderNotifying: entered)
    }
}
