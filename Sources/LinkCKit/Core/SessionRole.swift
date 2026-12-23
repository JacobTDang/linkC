import Foundation

/// What a session is for. An orchestrator talks with the user and starts managers, a manager leads one piece of
/// work and starts workers, and a worker carries out one task. The user can label any session; one linkC started
/// for a delegated task is what it was started as.
public enum SessionRole: String, Codable, Sendable, CaseIterable {
    case orchestrator, manager, worker

    /// The word on the session's row.
    public var tag: String {
        switch self {
        case .orchestrator: return "orch"
        case .manager: return "mgr"
        case .worker: return "worker"
        }
    }

    /// The user's label when there is one, else what linkC started the session as. A manager the user types into
    /// is still a manager; a worker they type into is theirs, so it has no role any more.
    public static func of(_ session: Session, label: SessionRole?) -> SessionRole? {
        if let label { return label }
        if session.isManager { return .manager }
        return session.isWorker ? .worker : nil
    }
}

/// What linkC started a session for: bound to the session, and kept with it across a relaunch.
public struct SessionOrigin: Codable, Equatable, Sendable {
    /// `.manager` or `.worker`.
    public let role: SessionRole
    /// The task it was started for or, for a worker, was last given. A manager carries this one task only.
    public let taskId: String
    /// The session that delegated that task, when one is known.
    public let parentSessionId: String?
    /// The project it works for when its own folder is a git worktree made for the work; nil for one in the
    /// project's folder.
    public let homeProject: String?

    public init(role: SessionRole, taskId: String, parentSessionId: String?, homeProject: String?) {
        self.role = role
        self.taskId = taskId
        self.parentSessionId = parentSessionId
        self.homeProject = homeProject
    }

    /// The origin `task` gives the session in `folder` that carries it. `parent` is the session that delegated it,
    /// while it is open: what it starts in its own folder, or in a worktree of that, works for the project it does.
    init(_ task: TaskRecord, in folder: String, parent: Session?) {
        let from = task.worktreeOf ?? folder
        let inherited = parent?.cwd == from ? parent?.origin?.homeProject : nil
        self.init(role: task.isForManager ? .manager : .worker, taskId: task.id, parentSessionId: task.fromSessionId,
                  homeProject: inherited ?? task.worktreeOf)
    }
}

extension Session {
    /// linkC started it to lead a piece of work.
    public var isManager: Bool { origin?.role == .manager }

    /// It was started to lead `task`. Asked of the session and not of the task's own `role`: an agent whose
    /// linkc-mcp is older than roles rewrites the inbox without them.
    func leads(_ task: TaskRecord) -> Bool { isManager && origin?.taskId == task.id }
}
