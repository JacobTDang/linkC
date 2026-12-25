import Foundation
import CryptoKit

// MARK: - Task lifecycle

/// Lifecycle state of a delegated task. See spec §5.1 for the transition table.
public enum TaskState: String, Codable, Sendable, CaseIterable {
    case gating, queued, delivered, started, reported, done, failed, cancelled, expired

    public var isOpen: Bool {
        switch self {
        case .gating, .queued, .delivered, .started, .reported: return true
        case .done, .failed, .cancelled, .expired: return false
        }
    }

    public func canTransition(to next: TaskState) -> Bool {
        switch (self, next) {
        case (.gating, .queued), (.gating, .cancelled), (.gating, .expired):
            return true
        case (.queued, .delivered), (.queued, .cancelled), (.queued, .expired), (.queued, .failed):
            return true
        case (.delivered, .started), (.delivered, .reported), (.delivered, .failed),
             (.delivered, .cancelled), (.delivered, .expired):
            return true
        case (.started, .reported), (.started, .failed), (.started, .cancelled), (.started, .expired):
            return true
        case (.reported, .done), (.reported, .failed), (.reported, .cancelled), (.reported, .expired):
            return true
        default:
            return false
        }
    }
}

/// The assignee's report, supplied through `linkc_complete_task`. For a verified task it is a
/// claim: linkC decides the outcome by running the verification at `sha`.
public struct TaskReport: Codable, Sendable, Equatable {
    public static let summaryLimit = 1_000

    public let status: String   // "done" | "failed"
    public let summary: String
    public let sha: String?
    public let commits: [String]

    public init(status: String, summary: String, sha: String? = nil, commits: [String] = []) {
        self.status = status
        self.summary = summary
        self.sha = sha
        self.commits = commits
    }
}

/// How linkC checks a task: the delegator's tests, committed at `baseSha` on `branch`, run by `command`.
public struct Verification: Codable, Sendable, Equatable {
    public static let defaultTimeoutSeconds = 600
    public static let timeoutRange = 1...3600

    public let branch: String
    public let baseSha: String
    public let command: String
    public let testPaths: [String]
    public let timeoutSeconds: Int

    public init(branch: String, baseSha: String, command: String, testPaths: [String],
                timeoutSeconds: Int = Verification.defaultTimeoutSeconds) {
        self.branch = branch
        self.baseSha = baseSha
        self.command = command
        self.testPaths = testPaths
        self.timeoutSeconds = timeoutSeconds
    }

    /// Nil when valid; otherwise what is wrong.
    public var validationError: String? {
        if branch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "branch is empty" }
        if command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "command is empty" }
        if testPaths.isEmpty { return "test_paths is empty" }
        if baseSha.count != 40 || !baseSha.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) {
            return "base_sha must be a full 40-character lowercase SHA"
        }
        if !Verification.timeoutRange.contains(timeoutSeconds) { return "timeout_seconds must be between 1 and 3600" }
        return nil
    }
}

/// The result of a gate or a verification. `passed` means the check succeeded: for the gate,
/// that the tests ran and failed at base; for verification, that they passed at `sha`.
public struct Verdict: Codable, Sendable, Equatable {
    public static let tailLimit = 2_000

    public let passed: Bool
    public let sha: String?        // the commit the command ran at; nil if it never ran
    public let exitStatus: Int32?  // nil if the command never finished
    public let reason: String?     // set whenever passed == false
    public let stdoutTail: String
    public let stderrTail: String
    public let ranAt: Date

    public init(passed: Bool, sha: String?, exitStatus: Int32?, reason: String?,
                stdoutTail: String, stderrTail: String, ranAt: Date = Date()) {
        self.passed = passed
        self.sha = sha
        self.exitStatus = exitStatus
        self.reason = reason
        self.stdoutTail = stdoutTail
        self.stderrTail = stderrTail
        self.ranAt = ranAt
    }

    /// A failed verdict reached without the command finishing.
    public static func notRun(reason: String, sha: String? = nil) -> Verdict {
        Verdict(passed: false, sha: sha, exitStatus: nil, reason: reason, stdoutTail: "", stderrTail: "")
    }
}

/// A delegated unit of work with exactly one assignee and an exclusive lease on `files`.
public struct TaskRecord: Codable, Sendable, Identifiable, Equatable {
    public static let leaseDuration: TimeInterval = 4 * 3600
    /// A manager's task lasts as long as the work of all its workers.
    public static let managerLeaseDuration: TimeInterval = 24 * 3600
    /// Cap on `context` and on `outputFormat`, each. `prompt` has none, so this is the size a sender may
    /// spend on background or on the shape of the answer.
    public static let briefFieldLimit = 8_000

    public let id: String
    public let fromAgent: AgentKind
    /// The delegator's own linkC session (its `LINKC_SESSION`), when the caller runs inside one.
    /// The relay never assigns a task back to it: that terminal is mid-turn, so the frame would
    /// land in its composer unsent.
    public let fromSessionId: String?
    /// Which model tier this task runs on. Optional for one reason: `loadUnlocked` throws on a
    /// decode error, so a required field would make every task row written before tiers existed
    /// unreadable and take the inbox with it. `nil` means "written before tiers" and keeps the
    /// pre-tier routing; every task created from here on carries one. A task with `model` set
    /// has no tier.
    public let tier: ModelTier?
    /// A specific model of `toAgent`, as an alternative to `tier`. Optional so rows written
    /// before model-per-task still decode. A task with a model has no `tier`.
    public let model: String?
    /// Reasoning effort for the worker launch. Optional so rows written before efforts existed
    /// still decode; `nil` means "use the tier's configured effort at launch" (or none, for an
    /// agent that cannot take one).
    public let effort: ReasoningEffort?
    public let toAgent: AgentKind
    public var assigneeSessionId: String?
    public let prompt: String
    public let files: [String]
    public var state: TaskState
    public let hop: Int
    public let createdAt: Date
    /// When the task actually entered `.queued` — creation time for a task with no gate, or the
    /// moment its gate passed for one that started `.gating`. `expireTasks`'s 60-minute queued
    /// budget measures from here, not `createdAt`: a task that spent most of an hour gating
    /// (waiting for a run to start, or for the run itself) used to have that time count against
    /// its delivery window too, expiring it the instant it became deliverable. Optional for the
    /// same reason as `tier`: `loadUnlocked` throws on a decode error, so a required field would
    /// make every task row written before this existed unreadable and take the inbox with it. A
    /// task still `.gating` has no value here yet.
    public var queuedAt: Date?
    public var deliveredAt: Date?
    public var startedAt: Date?
    public var finishedAt: Date?
    public var leaseExpiresAt: Date
    public var report: TaskReport?
    public var cancelReason: String?
    public var unreportedTurnEndNotified: Bool
    /// When linkC typed the "your turn ended with this task still open" line into the assignee, the first time
    /// its turn ended without a report. The next such turn tells the delegator. Optional for the same reason as
    /// `tier`: a row written before nudges has no such key and must still decode.
    public var unreportedTurnEndNudgedAt: Date?
    /// When the watchdog last reported this task stuck; cleared when it moves again so a later
    /// stall reports again. Optional for the same reason as `tier`: `loadUnlocked` throws on a
    /// decode error, so a required field would make every task row written before the watchdog
    /// unreadable and take the inbox with it.
    public var stuckNotifiedAt: Date?
    public var verification: Verification?
    public var gate: Verdict?
    public var verdict: Verdict?
    /// Who holds the repository while this task's gate or verification waits for it, as "1234 (swift test)";
    /// nil when nothing is in the way. Set by the relay when it finds the repository held, and cleared when
    /// the run starts. Optional for the same reason as `tier`: an older row has no such key and must still decode.
    public var verificationHeldBy: String?
    /// Set when the delegator or the worker asked for the assignee's session to be closed. Optional
    /// for the same reason as `tier`: `loadUnlocked` throws on a decode error, so a required field
    /// would make every task row written before it unreadable and take the inbox with it. An
    /// older build ignores the key on a row that has one.
    public var closeRequest: CloseRequest?
    /// The one session this task may be delivered to: the session the `linkc --task` command opened for
    /// it. nil: any session of `toAgent` that can carry it. Optional for the same reason as `tier`.
    public var targetSessionId: String?
    /// Canonical path of the project that sent this task, when it came from another project.
    public let fromProject: String?
    /// True for an ask (`linkc_ask`). Stored as Optional so older rows decode; use `isQuestion`.
    public let question: Bool?
    /// What the sender says the worker cannot see: files, what was tried, constraints and why. Optional
    /// for the same reason as `tier`: an older row has no such key and must still decode.
    public let context: String?
    /// What the sender needs back, and in what shape. Optional for the same reason as `context`.
    public let outputFormat: String?
    /// The git worktree the task was delegated into, as a canonical path: the folder its worker works in, and
    /// the project this task's inbox belongs to. nil for a task delegated to a project's own folder. Optional
    /// for the same reason as `tier`: an older row has no such key and must still decode.
    public let worktreePath: String?
    /// For a task cancelled because its agent hit a limit: the id of the copy that carries on with the same work
    /// on another agent. nil for every other task. Optional for the same reason as `tier`.
    public var reroutedTo: String?
    /// What the session that carries the task is started as; nil for a worker. Optional for the same reason as `tier`.
    public let role: SessionRole?
    /// The project whose repository `worktreePath` is a worktree of: the sender's own, unless it named another.
    /// Optional for the same reason as `tier`.
    public let worktreeOf: String?

    public var isForManager: Bool { role == .manager }
    /// How long the task may go without a report once it is delivered or started.
    public var leaseSpan: TimeInterval { isForManager ? Self.managerLeaseDuration : Self.leaseDuration }
    public var shortId: String { String(id.prefix(8)) }
    public var isQuestion: Bool { question == true }

    public init(
        id: String = UUID().uuidString,
        fromAgent: AgentKind,
        fromSessionId: String? = nil,
        tier: ModelTier? = nil,
        model: String? = nil,
        effort: ReasoningEffort? = nil,
        toAgent: AgentKind,
        assigneeSessionId: String? = nil,
        prompt: String,
        files: [String] = [],
        state: TaskState = .queued,
        hop: Int = 0,
        createdAt: Date = Date(),
        queuedAt: Date? = nil,
        deliveredAt: Date? = nil,
        startedAt: Date? = nil,
        finishedAt: Date? = nil,
        leaseExpiresAt: Date? = nil,
        report: TaskReport? = nil,
        cancelReason: String? = nil,
        unreportedTurnEndNotified: Bool = false,
        unreportedTurnEndNudgedAt: Date? = nil,
        stuckNotifiedAt: Date? = nil,
        verification: Verification? = nil,
        gate: Verdict? = nil,
        verdict: Verdict? = nil,
        verificationHeldBy: String? = nil,
        closeRequest: CloseRequest? = nil,
        targetSessionId: String? = nil,
        fromProject: String? = nil,
        isQuestion: Bool = false,
        context: String? = nil,
        outputFormat: String? = nil,
        worktreePath: String? = nil,
        role: SessionRole? = nil,
        worktreeOf: String? = nil
    ) {
        self.id = id
        self.role = role
        self.worktreeOf = worktreeOf
        self.fromAgent = fromAgent
        self.fromSessionId = fromSessionId
        self.tier = tier
        self.model = model
        self.effort = effort
        self.toAgent = toAgent
        self.assigneeSessionId = assigneeSessionId
        self.prompt = prompt
        self.files = files
        self.state = state
        self.hop = hop
        self.createdAt = createdAt
        self.queuedAt = queuedAt ?? (state == .queued ? createdAt : nil)
        self.deliveredAt = deliveredAt
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.leaseExpiresAt = leaseExpiresAt
            ?? createdAt.addingTimeInterval(role == .manager ? Self.managerLeaseDuration : Self.leaseDuration)
        self.report = report
        self.cancelReason = cancelReason
        self.unreportedTurnEndNotified = unreportedTurnEndNotified
        self.unreportedTurnEndNudgedAt = unreportedTurnEndNudgedAt
        self.stuckNotifiedAt = stuckNotifiedAt
        self.verification = verification
        self.gate = gate
        self.verdict = verdict
        self.verificationHeldBy = verificationHeldBy
        self.closeRequest = closeRequest
        self.targetSessionId = targetSessionId
        self.fromProject = fromProject
        self.question = isQuestion ? true : nil
        self.context = context
        self.outputFormat = outputFormat
        self.worktreePath = worktreePath
    }
}

// MARK: - Messages

/// What a message *is*. Only `.completion`, `.peerNote`, `.notice`, `.command` are created by v2;
/// `.task` exists to dispatch legacy v1 rows once after upgrade.
public enum MessageKind: String, Codable, Sendable {
    case task
    case completion
    case peerNote
    case notice
    case command
}

extension MessageKind {
    /// The kind as it reads in a sentence: `peerNote` is "peer note".
    var displayName: String { self == .peerNote ? "peer note" : rawValue }
}

/// Frame markers that identify linkC-generated text. A body beginning with any of these is
/// rejected by `InboxStore` so a forwarded message can never become the body of another.
public enum LinkCFrame {
    public static let taskPrefix = "[linkC task"
    public static let noticePrefix = "[linkC notice]"
    public static let peerNotePrefix = "[Peer Note from"
    public static let legacyCompletionPrefix = "[Task Completed by"
    public static let legacySystemNoticePrefix = "[System Notice]"

    public static let allMarkers: [String] = [
        taskPrefix, noticePrefix, peerNotePrefix, legacyCompletionPrefix, legacySystemNoticePrefix
    ]

    /// True when the first non-whitespace characters of `text` are a marker, read the way `text` is pasted: with
    /// its control characters gone (`pasteSafe`), so an escape in front of a marker does not hide it.
    public static func beginsWithMarker(_ text: String) -> Bool {
        let trimmed = pasteSafe(text).trimmingCharacters(in: .whitespacesAndNewlines)
        return allMarkers.contains { trimmed.hasPrefix($0) }
    }

    /// One tagged block, the shape every kind of content takes in a text linkC pastes into an agent:
    /// `<tag>`, the text and `</tag>`, each on its own line. `attribute` is the opening tag's one attribute,
    /// for the blocks that have one. The text is its writer's own and is not escaped, but it is made safe to
    /// paste (`pasteSafe`) and trimmed. Nil when none is left, so a block is never empty. Every text a sender
    /// or a worker wrote reaches an agent through here, so this is the one place that cleans it.
    public static func block(_ tag: String, _ text: String?, attribute: (name: String, value: String)? = nil) -> String? {
        guard let text = text.map(pasteSafe)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        let opening = attribute.map { "<\(tag) \($0.name)=\"\($0.value)\">" } ?? "<\(tag)>"
        return "\(opening)\n\(text)\n</\(tag)>"
    }

    /// `text` as it may be pasted into another agent's terminal: line endings are "\n" (a CRLF or a lone CR
    /// becomes one), and every control character is removed except "\n" and "\t": the C0 controls, DEL and
    /// the C1 controls. An escape sequence in the text would otherwise act on the terminal, and `ESC [ 201 ~`
    /// would end the bracketed paste early so the rest was typed as keystrokes.
    private static func pasteSafe(_ text: String) -> String {
        var safe = String.UnicodeScalarView()
        var previous: UInt32?
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x0A where previous == 0x0D: break
            case 0x0A, 0x0D: safe.append("\n")
            case 0x09: safe.append(scalar)
            case 0x00...0x1F, 0x7F...0x9F: break
            default: safe.append(scalar)
            }
            previous = scalar.value
        }
        return String(safe)
    }

    /// The text pasted into an agent: the `marker` line when there is one, then the blocks in order, one
    /// blank line apart, with the nil ones left out. The marker stays the first line so linkC recognizes
    /// its own messages by it.
    public static func compose(marker: String? = nil, blocks: [String?]) -> String {
        let body = blocks.compactMap { $0 }.joined(separator: "\n\n")
        guard let marker else { return body }
        return body.isEmpty ? marker : "\(marker)\n\(body)"
    }

    /// A composed prompt as one line for people to read, in the inbox listing and on the dashboard: the marker
    /// line and what the sender or worker wrote, without linkC's own structure. A line that is only the opening
    /// or closing tag of one of its blocks is left out, as are the contents of the `<context>` and
    /// `<instructions>` blocks (background and rules, not the message), and what is left has its whitespace
    /// and newlines collapsed to single spaces.
    public static func preview(_ prompt: String) -> String {
        var closing: String?  // the tag that ends the `<context>` or `<instructions>` block being skipped
        var kept: [String] = []
        for line in prompt.split(separator: "\n", omittingEmptySubsequences: false) {
            let tag = blockTag(on: line.trimmingCharacters(in: .whitespaces))
            if let skipUntil = closing {
                if tag == skipUntil { closing = nil }
                continue
            }
            switch tag {
            case "<context>": closing = "</context>"
            case "<instructions>": closing = "</instructions>"
            case nil: kept.append(String(line))
            default: break
            }
        }
        return kept.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `line` as a block tag with its attribute dropped (`<report from="codex">` is `<report>`) when it is
    /// nothing but the opening or closing tag of a block linkC writes; nil for any other line.
    private static func blockTag(on line: String) -> String? {
        guard line.hasPrefix("<"), line.hasSuffix(">") else { return nil }
        var name = Substring(line.dropFirst().dropLast())
        let isClosing = name.hasPrefix("/")
        if isClosing { name = name.dropFirst() }
        if !isClosing, name.hasPrefix("report from=\""), name.hasSuffix("\"") { name = "report" }
        guard ["context", "instructions", "task", "output_format", "report", "message"].contains(name) else { return nil }
        return isClosing ? "</\(name)>" : "<\(name)>"
    }

    /// The result pasted into a delegator: the marker line, then the worker's summary in a `<report>` block
    /// when it left one. Every completion line is built here, so the shape lives in one place. `worker` is
    /// the agent that wrote the report. No report, or one with a blank summary, stays one line. The summary
    /// is the worker's own text, trimmed and not escaped.
    public static func completionPrompt(taskId: String, body: String, report: TaskReport?, from worker: AgentKind) -> String {
        compose(marker: "\(taskPrefix) \(taskId.prefix(8))] \(body)",
                blocks: [block("report", report?.summary, attribute: (name: "from", value: worker.rawValue))])
    }

    /// A peer note as pasted: the marker line (with the sending project's name for a note from another
    /// project), then the sender's `context`, the `message`, and the `output_format` they asked for, each in
    /// its block. With `replyId`, the first eight characters of the note's id, a note from another project
    /// ends with the `<instructions>` that say how to answer it. A note from a session of the same project, with no
    /// other project to name, says to answer with `session: <fromSession>`.
    public static func peerNotePrompt(
        from sender: AgentKind, project: String?, body: String, context: String?, outputFormat: String?, replyId: String?,
        fromSession: String? = nil
    ) -> String {
        let marker = project.map { "\(peerNotePrefix) \(sender.displayName) · \($0)]" } ?? "\(peerNotePrefix) \(sender.displayName)]"
        let reply: String? = if let project, let replyId {
            "Reply with linkc_send_message(project: \"\(project)\", reply_to: \"\(replyId)\"). linkC uses reply_to to send your answer back to the session that wrote this note."
        } else if let fromSession {
            "Reply with linkc_send_message(session: \"\(fromSession)\"). linkC types your answer into the session that wrote this note."
        } else {
            nil
        }
        return compose(marker: marker, blocks: [
            block("context", context), block("message", body), block("output_format", outputFormat), block("instructions", reply),
        ])
    }

    /// A note from a mod as pasted: `[Peer Note from mod progress]`, then the `<message>`. A mod cannot be
    /// answered, so there are no reply instructions.
    public static func modNotePrompt(mod: String, body: String) -> String {
        compose(marker: "\(peerNotePrefix) mod \(mod)]", blocks: [block("message", body)])
    }

    /// Kind inference for v1 rows that carry no `kind` field.
    public static func inferLegacyKind(prompt: String) -> MessageKind {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(legacyCompletionPrefix) || trimmed.hasPrefix(taskPrefix) { return .completion }
        if trimmed.hasPrefix(legacySystemNoticePrefix) || trimmed.hasPrefix(noticePrefix) { return .notice }
        if trimmed.hasPrefix(peerNotePrefix) { return .peerNote }
        return .task
    }

    /// SHA-256 hex of `from|to|kind|prompt`; used for 24 h dedupe.
    public static func contentHash(from: AgentKind, to: AgentKind, kind: MessageKind, prompt: String) -> String {
        let material = "\(from.rawValue)|\(to.rawValue)|\(kind.rawValue)|\(prompt)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

extension Int {
    /// A limit as the errors and tool descriptions that state it write it: `8000` as "8,000".
    var withCommas: String { formatted(.number.locale(Locale(identifier: "en_US"))) }
}

/// Errors surfaced to callers as tool `isError` results.
public enum InboxError: Error, LocalizedError, Equatable {
    case leaseConflict(holders: [TaskRecord])
    case illegalTransition(taskId: String, from: TaskState, to: TaskState)
    case taskNotFound(String)
    case ambiguousTaskId(prefix: String, matches: [String])
    case ambiguousMessageId(prefix: String, matches: [String])
    /// A text the sender wrote begins with a linkC frame marker. `field` is its name as the sender knows it.
    case framedBody(field: String)
    case hopLimit(Int)
    case kindNotAllowed(MessageKind)
    case missingTaskId
    case emptySummary
    case invalidVerification(String)
    case summaryTooLong(count: Int)
    case briefFieldTooLong(name: String, count: Int)
    /// `argument` is named as a caller knows it (`output_format`).
    case argumentNotForKind(argument: String, belongsTo: MessageKind, given: MessageKind)
    case emptyPeerNote
    /// A task's prompt with no text in it. `field` is its name as the sender knows it.
    case emptyPrompt(field: String)
    case shaRequired
    case invalidReportStatus(String)
    case notVerified(String)
    case verificationPresent(String)
    case closeRefused(String)

    public var errorDescription: String? {
        switch self {
        case .leaseConflict(let holders):
            let list = holders.map { h in
                "\(h.files.joined(separator: ", ")) leased by \(h.toAgent.displayName) under task \(h.shortId) (\(h.state.rawValue))"
            }.joined(separator: "; ")
            return "Refused: \(list). Retry with force: true to override."
        case .illegalTransition(let taskId, let from, let to):
            return "Task \(taskId.prefix(8)) is \(from.rawValue); cannot move to \(to.rawValue)."
        case .taskNotFound(let id):
            return "Task \(id) not found."
        case .ambiguousTaskId(let prefix, let matches):
            let list = matches.map { "\($0.prefix(8)) (\($0))" }.joined(separator: ", ")
            return "Task id '\(prefix)' is ambiguous; it matches \(list). Pass the full id."
        case .ambiguousMessageId(let prefix, let matches):
            let list = matches.map { "\($0.prefix(8)) (\($0))" }.joined(separator: ", ")
            return "Message id '\(prefix)' is ambiguous; it matches \(list). Pass the full id."
        case .framedBody(let field):
            return "Rejected: the \(field) begins with a linkC frame marker; forwarded messages cannot be re-sent."
        case .hopLimit(let hop):
            return "Rejected: hop \(hop) exceeds the reroute limit of 2."
        case .kindNotAllowed(let kind):
            return "Rejected: message kind '\(kind.rawValue)' cannot be enqueued directly."
        case .missingTaskId:
            return "Rejected: completion messages require a task id."
        case .emptySummary:
            return "Rejected: summary must not be empty."
        case .invalidVerification(let reason):
            return "Rejected: invalid verify — \(reason)."
        case .summaryTooLong(let count):
            return "Rejected: summary is \(count) characters; the limit is \(TaskReport.summaryLimit.withCommas)."
        case .argumentNotForKind(let argument, let owner, let given):
            return "Rejected: \(argument) is only for a \(owner.displayName) message, not a \(given.displayName)."
        case .emptyPeerNote:
            return "Rejected: a note needs a message."
        case .emptyPrompt(let field):
            return "Rejected: the \(field) has no text; state the request."
        case .briefFieldTooLong(let name, let count):
            return "Rejected: the \(name) is \(count) characters; the limit is \(TaskRecord.briefFieldLimit.withCommas). Put the long material in a file in the project and point to it."
        case .shaRequired:
            return "Rejected: this task is verified; report the sha of your commit."
        case .invalidReportStatus(let status):
            return "Rejected: status must be \"done\" or \"failed\", not \"\(status)\"."
        case .notVerified(let id):
            return "Task \(id.prefix(8)) has no verification."
        case .verificationPresent(let id):
            return "Task \(id.prefix(8)) is verified; linkC must adjudicate it."
        case .closeRefused(let reason):
            return "Cannot close the worker: \(reason)"
        }
    }
}

/// Status of a cross-agent pending message in the inbox queue.
public enum MessageStatus: String, Codable, Sendable {
    case queued
    case delivering
    case delivered
    case failed
}

/// A short message routed to another agent (completion line, peer note, notice, or raw command).
public struct PendingMessage: Codable, Sendable, Identifiable, Equatable {
    /// Cap on a message body sent to another project (spec 2026-11-11 cross-project §6).
    public static let crossProjectMessageLimit = 2_000
    /// Cap on reply_to hops across projects; a message at depth `replyChainLimit - 1` cannot be replied to.
    public static let replyChainLimit = 10

    public var id: String
    public let fromAgent: AgentKind
    public let toAgent: AgentKind
    public let prompt: String
    public let claimedFiles: [String]
    public var status: MessageStatus
    public var rerouteCount: Int
    public let createdAt: Date
    public var deliveredAt: Date?
    public let kind: MessageKind
    public let taskId: String?
    public let contentHash: String
    /// The one session this message is for: the worker holding the task its sender named. Set, it
    /// goes there or nowhere, never to another session of `toAgent`. Separate from `taskId`, which
    /// routes a notice about a task to the task's delegator.
    public let toSessionId: String?
    /// Canonical path of the project that sent this message, when it came from another project.
    public let fromProject: String?
    /// The sending session's `LINKC_SESSION`, when the sender ran inside one.
    public let fromSessionId: String?
    /// How many cross-project replies deep this message is (0 for the first send).
    public let chainDepth: Int

    public init(
        id: String = UUID().uuidString,
        fromAgent: AgentKind,
        toAgent: AgentKind,
        prompt: String,
        claimedFiles: [String] = [],
        status: MessageStatus = .queued,
        rerouteCount: Int = 0,
        createdAt: Date = Date(),
        deliveredAt: Date? = nil,
        kind: MessageKind? = nil,
        taskId: String? = nil,
        contentHash: String? = nil,
        toSessionId: String? = nil,
        fromProject: String? = nil,
        fromSessionId: String? = nil,
        chainDepth: Int = 0
    ) {
        self.id = id
        self.fromAgent = fromAgent
        self.toAgent = toAgent
        self.prompt = prompt
        self.claimedFiles = claimedFiles
        self.status = status
        self.rerouteCount = rerouteCount
        self.createdAt = createdAt
        self.deliveredAt = deliveredAt
        let resolvedKind = kind ?? LinkCFrame.inferLegacyKind(prompt: prompt)
        self.kind = resolvedKind
        self.taskId = taskId
        self.contentHash = contentHash ?? LinkCFrame.contentHash(from: fromAgent, to: toAgent, kind: resolvedKind, prompt: prompt)
        self.toSessionId = toSessionId
        self.fromProject = fromProject
        self.fromSessionId = fromSessionId
        self.chainDepth = chainDepth
    }

    /// Whether `task`'s delegator sent it to the session that did the task, after that had ended. A mod's note is
    /// from nobody who waits on it.
    func isFollowUp(to task: TaskRecord) -> Bool {
        guard let worker = task.assigneeSessionId, let ended = task.finishedAt, let deliveredAt else { return false }
        return kind == .peerNote && toSessionId == worker && fromAgent == task.fromAgent && deliveredAt >= ended
            && (fromSessionId == nil || fromSessionId == task.fromSessionId)
            && !prompt.hasPrefix("\(LinkCFrame.peerNotePrefix) mod ")
    }

    private enum CodingKeys: String, CodingKey {
        case id, fromAgent, toAgent, prompt, claimedFiles, status, rerouteCount, createdAt, deliveredAt, kind, taskId, contentHash, toSessionId, fromProject, fromSessionId, chainDepth
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let fromAgent = try c.decode(AgentKind.self, forKey: .fromAgent)
        let toAgent = try c.decode(AgentKind.self, forKey: .toAgent)
        let prompt = try c.decode(String.self, forKey: .prompt)
        let kind = try c.decodeIfPresent(MessageKind.self, forKey: .kind) ?? LinkCFrame.inferLegacyKind(prompt: prompt)
        self.init(
            id: try c.decode(String.self, forKey: .id),
            fromAgent: fromAgent,
            toAgent: toAgent,
            prompt: prompt,
            claimedFiles: try c.decodeIfPresent([String].self, forKey: .claimedFiles) ?? [],
            status: try c.decode(MessageStatus.self, forKey: .status),
            rerouteCount: try c.decodeIfPresent(Int.self, forKey: .rerouteCount) ?? 0,
            createdAt: try c.decode(Date.self, forKey: .createdAt),
            deliveredAt: try c.decodeIfPresent(Date.self, forKey: .deliveredAt),
            kind: kind,
            taskId: try c.decodeIfPresent(String.self, forKey: .taskId),
            contentHash: try c.decodeIfPresent(String.self, forKey: .contentHash)
                ?? LinkCFrame.contentHash(from: fromAgent, to: toAgent, kind: kind, prompt: prompt),
            toSessionId: try c.decodeIfPresent(String.self, forKey: .toSessionId),
            fromProject: try c.decodeIfPresent(String.self, forKey: .fromProject),
            fromSessionId: try c.decodeIfPresent(String.self, forKey: .fromSessionId),
            chainDepth: try c.decodeIfPresent(Int.self, forKey: .chainDepth) ?? 0
        )
    }
}

/// Records rate limit or quota exhaustion status for an agent kind.
public struct AgentLimitStatus: Codable, Sendable, Equatable {
    public let agent: AgentKind
    public let reason: String
    public let limitedAt: Date
    public let cooldownExpiresAt: Date
    /// agy's quota pool (`gemini` or `claude-gpt`), or nil for a whole-agent limit (every other
    /// agent, and every limit written before pools). Optional so old rows still decode.
    public let pool: String?

    public init(
        agent: AgentKind,
        reason: String,
        limitedAt: Date = Date(),
        cooldownExpiresAt: Date,
        pool: String? = nil
    ) {
        self.agent = agent
        self.reason = reason
        self.limitedAt = limitedAt
        self.cooldownExpiresAt = cooldownExpiresAt
        self.pool = pool
    }
}

/// A task this project sent into another project's inbox (spec 2026-11-11 cross-project §5.4).
public struct SentTask: Codable, Equatable, Sendable {
    public let taskId: String
    public let project: String
    public let fromSessionId: String?
    public let createdAt: Date
    /// The agent that delegated the task and the one it was for: who a notice about it is from and to. nil in a
    /// record written before they were kept, which a notice cannot be addressed from.
    public let fromAgent: AgentKind?
    public let toAgent: AgentKind?
    /// True while the task may still be working: set when it is sent, and cleared when its report or end has gone
    /// home. nil in a record written before this was kept, which is read as closed.
    public var open: Bool?
    /// The ids this record stood for before a reroute made it follow a copy, oldest first. The id the delegator was
    /// given for the original still names a task in the folder, so it is looked up through here. nil when none.
    public var replaced: [String]?
    /// When the sweep found the folder gone with the task not known to have ended: the task is lost, and
    /// its delegator was told then. nil while it is not.
    public var lostAt: Date?

    public init(
        taskId: String, project: String, fromSessionId: String? = nil, createdAt: Date = Date(),
        fromAgent: AgentKind? = nil, toAgent: AgentKind? = nil, open: Bool? = nil, lostAt: Date? = nil,
        replaced: [String]? = nil
    ) {
        self.taskId = taskId
        self.project = project
        self.fromSessionId = fromSessionId
        self.createdAt = createdAt
        self.fromAgent = fromAgent
        self.toAgent = toAgent
        self.open = open
        self.lostAt = lostAt
        self.replaced = replaced
    }

    /// Whether the task may still be working. A record that does not say is closed, so an old one raises no alarm.
    public var isOpen: Bool { open == true }

    /// Whether its report may still come: open, and not lost with its folder.
    public var isAwaited: Bool { isOpen && lostAt == nil }

    /// True when the folder the task was sent to is no longer a directory. The inbox the task lived in went
    /// with it, so its state cannot be read: a removed git worktree, or a deleted or moved project.
    public var folderIsGone: Bool {
        var isDirectory: ObjCBool = false
        return !(FileManager.default.fileExists(atPath: project, isDirectory: &isDirectory) && isDirectory.boolValue)
    }

    /// What is said of a task whose folder is gone, in the words every caller uses for it. A task that was still
    /// open (or was marked lost) went with the folder, and no report will come. One that had finished left
    /// nothing in it that its delegator lacks: its report was delivered when it ended.
    public var goneNotice: String {
        if isOpen || lostAt != nil {
            return "Task \(taskId.prefix(8)) was sent to \(project), which no longer exists (a removed git worktree, or a deleted or moved project), so the task is gone and no report will come from it."
        }
        return "Task \(taskId.prefix(8)) was sent to \(project), which was removed after the task finished (a removed git worktree, or a deleted or moved project), so there is nothing left there to read. Whatever report it gave was delivered when it finished."
    }
}

/// Container stored at `<workspaceRoot>/.linkc/inbox.json`.
public struct Inbox: Codable, Sendable, Equatable {
    public static let currentVersion = 2

    public var version: Int
    public var workspacePath: String
    public var updatedAt: Date
    public var messages: [PendingMessage]
    public var agentLimits: [AgentLimitStatus]
    public var tasks: [TaskRecord]
    public var sentTasks: [SentTask]

    public init(
        version: Int = Inbox.currentVersion,
        workspacePath: String,
        updatedAt: Date = Date(),
        messages: [PendingMessage] = [],
        agentLimits: [AgentLimitStatus] = [],
        tasks: [TaskRecord] = [],
        sentTasks: [SentTask] = []
    ) {
        self.version = version
        self.workspacePath = workspacePath
        self.updatedAt = updatedAt
        self.messages = messages
        self.agentLimits = agentLimits
        self.tasks = tasks
        self.sentTasks = sentTasks
    }

    private enum CodingKeys: String, CodingKey {
        case version, workspacePath, updatedAt, messages, agentLimits, tasks, sentTasks
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            version: Inbox.currentVersion,
            workspacePath: try c.decode(String.self, forKey: .workspacePath),
            updatedAt: try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date(),
            messages: try c.decodeIfPresent([PendingMessage].self, forKey: .messages) ?? [],
            agentLimits: try c.decodeIfPresent([AgentLimitStatus].self, forKey: .agentLimits) ?? [],
            tasks: try c.decodeIfPresent([TaskRecord].self, forKey: .tasks) ?? [],
            sentTasks: try c.decodeIfPresent([SentTask].self, forKey: .sentTasks) ?? []
        )
    }
}

extension Inbox {
    /// Every limit on `agent` still running at `now`: one per quota pool for agy, otherwise at most one.
    public func liveLimits(for agent: AgentKind, now: Date = Date()) -> [AgentLimitStatus] {
        agentLimits.filter { $0.agent == agent && $0.cooldownExpiresAt > now }
    }

    /// The live limit to show for `agent`: the one that ends last, since that is when every pool is
    /// free again.
    public func liveLimit(for agent: AgentKind, now: Date = Date()) -> AgentLimitStatus? {
        liveLimits(for: agent, now: now).max { $0.cooldownExpiresAt < $1.cooldownExpiresAt }
    }
}
