import Foundation

/// Errors surfaced across linkC modules. Fail loud — never swallow these.
public enum LinkCError: Error, Sendable, Equatable {
    case parse(String)
    case process(String)
    case server(String)
    /// A store gave up waiting for its own advisory file lock (an inbox, a blackboard, ...). A
    /// contended lock is not a real failure — the row it would have touched just waits for the
    /// next retry — so callers match on this typed case rather than sniffing a `.server`
    /// message for wording like "timed out acquiring ... lock".
    case lockTimeout(String)
}

extension LinkCError: LocalizedError {
    /// The carried message IS the description — without this, `localizedDescription`
    /// collapses every error to a generic Foundation string and the detail is lost.
    public var errorDescription: String? {
        switch self {
        case .parse(let message), .process(let message), .server(let message), .lockTimeout(let message):
            return message
        }
    }
}

extension LinkCError: CustomStringConvertible {
    public var description: String { errorDescription ?? "" }
}

/// The lifecycle state of a single Claude Code session, derived purely from hook events.
public enum SessionState: String, Sendable, Codable, CaseIterable, Equatable {
    case starting            // tab launched, no hook seen yet
    case ready               // SessionStart seen; idle, awaiting first prompt
    case working             // a prompt is being processed
    case waitingPermission   // Claude needs a permission decision
    case waitingIdle         // Claude is idle, waiting for input
    case finished            // Claude finished responding (turn complete)
    case error               // turn ended on an API error
    case ended               // session terminated

    public enum Bucket: String, Sendable, Equatable { case idle, active, needsYou }

    public var bucket: Bucket {
        switch self {
        case .starting, .ready, .ended: return .idle
        case .working: return .active
        case .waitingPermission, .waitingIdle, .finished, .error: return .needsYou
        }
    }

    /// Whether entering this state is a candidate for a notification (subject to focus policy).
    public var isNotifiable: Bool { bucket == .needsYou }
}

/// A normalized hook event. `kind` is carried in the `X-LinkC-Event` header we configure,
/// so it never depends on parsing Claude's body event name.
public enum HookEventKind: String, Sendable, Equatable, CaseIterable {
    case sessionStart = "session_start"
    case userPromptSubmit = "user_prompt_submit"
    case notificationPermission = "notification_permission"
    case notificationIdle = "notification_idle"
    case stop = "stop"
    case stopFailure = "stop_failure"
    case sessionEnd = "session_end"
    /// A tool call ended (`PostToolUse` or `PostToolUseFailure`). The only sign a turn resumed
    /// after an answered permission prompt, since answering one submits no prompt.
    case toolFinished = "tool_finished"
    /// The CLI is about to ask you about a tool call, and takes linkC's answer first (`PermissionPrompt`). It
    /// moves no session: whether you were asked is known once a prompt is up.
    case permissionRequest = "permission_request"
}

public struct HookEvent: Sendable, Equatable {
    public let kind: HookEventKind
    /// From the `X-LinkC-Session` header. Empty/nil means an external (non-linkC) session → ignored.
    public let linkcSessionId: String?
    public let claudeSessionId: String?
    public let cwd: String?
    /// The session's transcript JSONL on disk — feeds the usage tracker.
    public let transcriptPath: String?
    /// Set when the event fired inside a subagent (`agent_id`); nil for the main conversation.
    public let agentId: String?
    /// What a `.permissionRequest` asks.
    public let permission: PermissionPrompt?
    /// Set when linkC's answer to this event can add context for the model.
    public let contextEvent: HookContextEvent?
    /// The file a finished tool call read or edited; nil for a call that failed or names no file.
    public let fileTouch: FileTouch?
    /// Why the parts above could not be read from a payload that should have them. Names the shape, never
    /// a value from the payload.
    public let unreadable: String?
    /// From the `X-LinkC-Launch` header: which process of the session sent it (`SessionLaunches`).
    public let launchId: String?

    public init(
        kind: HookEventKind,
        linkcSessionId: String?,
        claudeSessionId: String?,
        cwd: String?,
        transcriptPath: String? = nil,
        agentId: String? = nil,
        permission: PermissionPrompt? = nil,
        contextEvent: HookContextEvent? = nil,
        fileTouch: FileTouch? = nil,
        unreadable: String? = nil,
        launchId: String? = nil
    ) {
        self.kind = kind
        self.linkcSessionId = (linkcSessionId?.isEmpty ?? true) ? nil : linkcSessionId
        self.claudeSessionId = claudeSessionId
        self.cwd = cwd
        self.transcriptPath = transcriptPath
        self.agentId = agentId
        self.permission = permission
        self.contextEvent = contextEvent
        self.fileTouch = fileTouch
        self.unreadable = unreadable
        self.launchId = launchId
    }
}

/// One managed Claude Code session.
public struct Session: Sendable, Identifiable, Equatable {
    /// linkC's own id (UUID string), injected as `LINKC_SESSION` and the kitty `linkc_session` user var.
    public let id: String
    /// The agent's own conversation id: Claude's, once a hook event has bound it, or OpenCode's: the
    /// conversation it reopened, or the one OpenCode named after the first message, once linkC has
    /// learned its id (`OpenCodeConversations`).
    public var claudeSessionId: String?
    public private(set) var cwd: String
    public var title: String
    public var state: SessionState
    /// When `state` last actually changed — feeds the age shown on a row. A re-asserted
    /// identical state never resets it.
    public var stateChangedAt: Date
    /// What the session reads as again once the question it asks you is answered: a subagent can ask while the
    /// main turn works, ends or has ended. Set while `state` is `.waitingPermission`, nil otherwise.
    public internal(set) var underQuestion: SessionState?
    /// When the current turn began: the last move into `.working` from any state other than
    /// `.waitingPermission`.
    public var turnStartedAt: Date
    /// When the session last left `.working`: its last request to the model went out about then,
    /// so a provider's prompt-cache lifetime counts from here. Nil until a turn has run.
    public var turnEndedAt: Date?
    public var agentKind: AgentKind
    /// The model this session was launched with, and the tier it was launched for. Set once at
    /// launch: a pinned session is never switched out from under the person using it, so the
    /// relay can trust this when it picks an assignee.
    public var model: String?
    public var modelTier: ModelTier?
    /// The reasoning effort this session was launched for: its task's, or its tier's from Settings.
    /// Set once at launch, like `modelTier`, so the relay only hands it tasks at that effort. linkC
    /// passes it to the CLI where the agent, and for agy the model, takes it (`AgyEffort`).
    public var effort: ReasoningEffort?
    /// A session linkC started to carry a delegated task, not one the user opened. Closed once it
    /// has been idle since its tasks ended (`WorkerReaper.completionGrace`) or with no task for
    /// `WorkerReaper.idleGrace`; typing into it makes it the user's.
    public var isWorker: Bool
    /// A session linkC did not launch: the user started the agent in a terminal, and the session stands
    /// for that terminal while the agent runs. Its id is the terminal's, and it pins no model, tier or
    /// effort. The relay addresses it only by its id, never picks it for a task (`canCarry`), and linkC
    /// never records or relaunches it.
    public var adoptedTerminal: Bool
    /// Whether the folder's newest conversation for the agent is sure to be this session's (`SessionRestart`).
    public var folderConversation: FolderConversation
    /// What linkC started the session for; nil for one the user opened, and for a worker an older linkC started.
    public internal(set) var origin: SessionOrigin?

    public init(
        id: String,
        cwd: String,
        title: String,
        state: SessionState = .starting,
        claudeSessionId: String? = nil,
        stateChangedAt: Date = Date(),
        turnStartedAt: Date? = nil,
        turnEndedAt: Date? = nil,
        agentKind: AgentKind = .claude,
        model: String? = nil,
        modelTier: ModelTier? = nil,
        effort: ReasoningEffort? = nil,
        isWorker: Bool = false,
        adoptedTerminal: Bool = false,
        folderConversation: FolderConversation = .unspoken,
        origin: SessionOrigin? = nil
    ) {
        self.id = id
        self.cwd = ProjectPath.canonical(cwd)
        self.title = title
        self.state = state
        self.claudeSessionId = claudeSessionId
        self.stateChangedAt = stateChangedAt
        self.turnStartedAt = turnStartedAt ?? stateChangedAt
        self.turnEndedAt = turnEndedAt
        self.agentKind = agentKind
        self.model = model
        self.modelTier = modelTier
        self.effort = effort
        self.isWorker = isWorker
        self.adoptedTerminal = adoptedTerminal
        self.folderConversation = folderConversation
        self.origin = origin
    }
}

extension Session {
    /// Whether the relay may hand `task` to this session: the same agent kind, the pinned tier
    /// when the task names one, the same model when the task names one, the same effort when the
    /// task names one, and, for a task pinned to a session, only that session. A task written before tiers has none and keeps the rule
    /// that any session of its kind will do. Never the session that delegated it, whose terminal
    /// is mid-turn. An adopted terminal takes only a task pinned to it: no one chose it for the work.
    /// A manager's task goes only to the session started for it, so a manager begins with an empty context, and a
    /// manager takes no other task unless it is pinned to it.
    /// Whether the session is idle and in the right workspace is the caller's to check.
    func canCarry(_ task: TaskRecord) -> Bool {
        agentKind == task.toAgent && id != task.fromSessionId
            && (!adoptedTerminal || task.targetSessionId == id)
            && (isManager ? leads(task) || task.targetSessionId == id : !task.isForManager)
            && (task.tier == nil || modelTier == task.tier)
            && (task.model == nil || model == task.model)
            && (task.effort == nil || effort == task.effort)
            && (task.targetSessionId == nil || id == task.targetSessionId)
    }
}

/// Represents a collaborative swarm of multiple AI agents working in the same workspace directory.
public struct ProjectSwarm: Sendable, Identifiable, Equatable {
    public var id: String { workspacePath }
    public let workspacePath: String
    public let activeAgents: [AgentKind]
    public let collisions: [CollisionWarning]

    public init(
        workspacePath: String,
        activeAgents: [AgentKind],
        collisions: [CollisionWarning] = []
    ) {
        self.workspacePath = workspacePath
        self.activeAgents = activeAgents
        self.collisions = collisions
    }
}

/// Screens opened from the sidebar, shown in the right pane — layered over any selected
/// terminal until closed.
public enum PanelScreen: String, CaseIterable, Identifiable, Sendable {
    case newSession
    case mcpServers
    case skills
    case terminals
    case toolServers
    case settings
    case activity

    public var id: String { rawValue }
}
