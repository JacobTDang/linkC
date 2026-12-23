import Foundation
import Darwin
import os

/// Dedupes a repeated NSLog by (path, mtime) so a persistently-corrupt state file logs once per
/// change instead of once per read — `InboxStore` and `BlackboardStore` are both constructed
/// fresh for nearly every call, and the relay reads `inbox.json` from several phases every tick
/// (~1s), so an unguarded log would otherwise fire many times a second for the same file. Shared
/// process-wide via `shared`, not per-instance, since a fresh store instance remembers nothing.
final class LoggedFailureTracker: Sendable {
    static let shared = LoggedFailureTracker()

    private let seen = OSAllocatedUnfairLock<[String: Date?]>(initialState: [:])

    /// True the first time `path` is seen, or when `mtime` differs from what was last logged for
    /// it (a later save — even one that again fails to decode — has a different mtime and earns
    /// its own log). False for a repeat of the same (path, mtime) pair.
    func shouldLog(path: String, mtime: Date?) -> Bool {
        seen.withLock { cache in
            if let existing = cache[path], existing == mtime { return false }
            cache[path] = mtime
            return true
        }
    }
}

/// Thread-safe and process-safe storage manager for `<workspaceRoot>/.linkc/inbox.json`.
/// Employs Darwin `flock(fd, LOCK_EX)` advisory locking and atomic temporary file replacement,
/// matching the locking and persistence architecture of `BlackboardStore`.
public final class InboxStore: Sendable {
    public let workspaceRoot: String

    /// Test-only fault injection, keyed by the id a call is about — a task id for `task(id:)`,
    /// a message id for `markMessageDelivered(id:)`. When it returns non-nil for that id, the
    /// call throws it instead of touching disk. Lets a test isolate exactly one store call from
    /// every other phase in the same relay tick, which a whole-file `flock` cannot do — that
    /// blocks every phase, not just the one under test.
    private let failureInjector: (@Sendable (String) -> Error?)?

    public init(workspaceRoot: String) {
        self.workspaceRoot = (workspaceRoot as NSString).standardizingPath
        self.failureInjector = nil
    }

    init(workspaceRoot: String, failureInjector: @escaping @Sendable (String) -> Error?) {
        self.workspaceRoot = (workspaceRoot as NSString).standardizingPath
        self.failureInjector = failureInjector
    }

    private var linkcDirectory: URL {
        URL(fileURLWithPath: workspaceRoot, isDirectory: true).appendingPathComponent(".linkc", isDirectory: true)
    }

    var inboxURL: URL {
        linkcDirectory.appendingPathComponent("inbox.json")
    }

    private var lockURL: URL {
        linkcDirectory.appendingPathComponent(".inbox.lock")
    }

    private var decoder: JSONDecoder {
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return dec
    }

    private var encoder: JSONEncoder {
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }

    private func ensureDirectoryExists() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: linkcDirectory.path) {
            try fm.createDirectory(at: linkcDirectory, withIntermediateDirectories: true)
        }
    }

    /// Acquires an exclusive file lock, executes the block, and releases the lock.
    /// If `timeout > 0`, polls with non-blocking `flock(..., LOCK_EX | LOCK_NB)` until acquired or timed out.
    /// If `timeout <= 0`, blocks indefinitely.
    func withFileLock<T>(timeout: TimeInterval = 5.0, _ body: () throws -> T) throws -> T {
        try ensureDirectoryExists()
        let fd = open(lockURL.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            throw LinkCError.server("Failed to open inbox lock file at \(lockURL.path)")
        }
        defer {
            flock(fd, LOCK_UN)
            close(fd)
        }

        if timeout > 0 {
            let start = Date()
            var acquired = false
            while !acquired {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    acquired = true
                    break
                }
                let err = errno
                if err == EWOULDBLOCK || err == EAGAIN {
                    if Date().timeIntervalSince(start) >= timeout {
                        throw LinkCError.lockTimeout("Timed out acquiring inbox lock after \(timeout)s at \(lockURL.path)")
                    }
                    usleep(5_000) // 5ms sleep between attempts
                } else {
                    throw LinkCError.server("Failed to acquire flock on \(lockURL.path): errno \(err)")
                }
            }
        } else {
            guard flock(fd, LOCK_EX) == 0 else {
                throw LinkCError.server("Failed to acquire flock on \(lockURL.path): errno \(errno)")
            }
        }

        return try body()
    }

    /// Loads the inbox from disk without locking. Internal use inside locked regions.
    /// A missing file is an empty inbox. A file that does not decode throws: every write loads
    /// first, so the file is never replaced, and the tasks a newer linkC wrote there survive.
    /// Always reads the file — never the cache — so a read-modify-write builds on what is there
    /// now, including another process's write. What it decodes refreshes the cache for
    /// read-only callers.
    private func loadUnlocked() throws -> Inbox {
        let path = inboxURL.path
        guard let file = try FileIdentity.read(path) else {
            InboxReadCache.shared.forget(path: path)
            return Inbox(workspacePath: workspaceRoot)
        }
        StateFileReadCounter.shared.record(path: path)
        do {
            let inbox = try decoder.decode(Inbox.self, from: file.data)
            InboxReadCache.shared.store(inbox, at: path, identity: file.identity)
            return inbox
        } catch {
            InboxReadCache.shared.forget(path: path)
            let mtime = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
            if LoggedFailureTracker.shared.shouldLog(path: path, mtime: mtime) {
                NSLog("linkC: inbox.json at %@ could not be decoded — %@; leaving it untouched. It may have been written by a newer linkC.",
                      path, String(describing: error))
            }
            throw LinkCError.server(
                "inbox.json at \(path) could not be decoded (\(error)); leaving it untouched. It may have been written by a newer linkC."
            )
        }
    }

    /// The inbox for a read-only question. Served from `InboxReadCache` while the file still has
    /// the identity it was decoded at, without the lock or a read: a writer publishes by renaming
    /// a finished temp file over `inbox.json`, so an unchanged identity means the cached copy is
    /// what a locked read would return this instant, and a write still in flight has not landed.
    /// An absent file is an empty inbox and is not created here. Any change of identity goes to
    /// disk under the lock, and a file that does not decode still throws.
    private func snapshot(timeout: TimeInterval) throws -> Inbox {
        let path = inboxURL.path
        switch try FileIdentity.probe(path) {
        case .missing:
            InboxReadCache.shared.forget(path: path)
            return Inbox(workspacePath: workspaceRoot)
        case .present(let identity):
            if let cached = InboxReadCache.shared.inbox(at: path, matching: identity) { return cached }
            return try withFileLock(timeout: timeout) { try loadUnlocked() }
        }
    }

    /// The inbox as it is on disk now, for a view: nil when there is none. It never waits for the lock, which a view
    /// body must not; a writer renames a finished file into place, so what is read is whole.
    public func current() throws -> Inbox? {
        let path = inboxURL.path
        guard case .present(let identity) = try FileIdentity.probe(path) else { return nil }
        return try InboxReadCache.shared.inbox(at: path, matching: identity) ?? loadUnlocked()
    }

    /// Saves the inbox atomically via a temporary file without locking. Internal use inside locked regions.
    /// Automatically prunes delivered messages older than 24 hours and caps total message history
    /// to the most recent 100 entries so inbox.json does not grow unboundedly.
    private func saveUnlocked(_ inbox: Inbox) throws {
        var prunedInbox = inbox
        let now = Date()
        let cutoff = now.addingTimeInterval(-24 * 3600)
        prunedInbox.messages.removeAll { msg in
            if msg.status == .delivered, let deliveredAt = msg.deliveredAt {
                return deliveredAt < cutoff
            }
            return false
        }
        if prunedInbox.messages.count > 100 {
            // Sacrifice delivered rows before undelivered ones: a dropped queued completion means
            // a delegator never learns its task finished. If queued rows alone exceed the cap,
            // keep them all — the cap is cosmetic and must never cost undelivered work.
            let queued = prunedInbox.messages.filter { $0.status != .delivered }
            // Ascending by createdAt BEFORE the slice: `.suffix` keeps whatever currently sits at
            // the end of the array, which is only "the newest" when the array happens to already
            // be in time order. Nothing upstream guarantees that (a clock skew, or messages
            // merged from more than one write), so sort first or the wrong (older) delivered rows
            // can be the ones kept.
            let delivered = prunedInbox.messages.filter { $0.status == .delivered }.sorted { $0.createdAt < $1.createdAt }
            let room = max(0, 100 - queued.count)
            prunedInbox.messages = (delivered.suffix(room) + queued).sorted { $0.createdAt < $1.createdAt }
        }
        prunedInbox.tasks.removeAll { task in
            guard !task.state.isOpen else { return false }
            return (task.finishedAt ?? task.createdAt) < cutoff
        }
        prunedInbox.version = Inbox.currentVersion

        try ensureDirectoryExists()
        let data = try encoder.encode(prunedInbox)
        let tmpURL = linkcDirectory.appendingPathComponent("inbox.tmp.\(UUID().uuidString)")
        try data.write(to: tmpURL, options: .atomic)
        guard rename(tmpURL.path, inboxURL.path) == 0 else {
            let failure = errno
            throw LinkCError.server("Failed to rename \(tmpURL.path) to \(inboxURL.path): errno \(failure)")
        }
        sweepStaleTempFiles()
    }

    /// Deletes `.linkc/inbox.tmp.*` siblings older than an hour. A crash between the temp write
    /// above and its rename leaves one of these behind forever — nothing else ever revisits
    /// them. Piggybacks on every successful save rather than adding a timer; a failed removal
    /// here is dropped on purpose, not masked: the file is inert (never read by `loadUnlocked`)
    /// and the next successful save tries the sweep again.
    private func sweepStaleTempFiles() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: linkcDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for url in entries where url.lastPathComponent.hasPrefix("inbox.tmp.") {
            guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// The current inbox, for reading. Serves the cached decode while the file is unchanged.
    public func load(timeout: TimeInterval = 5.0) throws -> Inbox {
        try snapshot(timeout: timeout)
    }

    /// True when any message is `.queued`, or any task `state.isOpen` — the sweep serves such folders.
    public func hasOpenWork(timeout: TimeInterval = 5.0) throws -> Bool {
        let inbox = try snapshot(timeout: timeout)
        return inbox.messages.contains { $0.status == .queued }
            || inbox.tasks.contains { $0.state.isOpen }
    }

    /// Public raw save for testing or explicit writes.
    public func saveRaw(_ inbox: Inbox, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            try saveUnlocked(inbox)
        }
    }

    /// Enqueues a short, kind-tagged message. The store composes the frame; callers pass the bare body.
    /// Rejects framed bodies (loop guard), `.task` kind, completions without a task id, and 24 h duplicates.
    /// `toSessionId` addresses it to one session (`PendingMessage.toSessionId`).
    /// `fromProject` / `fromSessionId` / `chainDepth` stamp a cross-project peer note (spec §6); a
    /// duplicate must match all three, so two senders of one text are two messages.
    /// `report` is the worker's report for a `.completion`: its summary rides under the marker line in a
    /// `<report>` block (`LinkCFrame.completionPrompt`). The loop guard reads `body` alone, so a report
    /// never trips it. `context` and `outputFormat` are the sender's for a `.peerNote`, each in a block of its
    /// own beside the `<message>` (`LinkCFrame.peerNotePrompt`); like the body they are refused when they
    /// begin with a frame marker. `fromMod` is the name of the mod a `.peerNote` is from, for a note a mod's
    /// `$.session.send` queues. An argument given to a kind it does not belong to is refused, not dropped.
    public func enqueue(
        from: AgentKind,
        to: AgentKind,
        kind: MessageKind,
        taskId: String? = nil,
        toSessionId: String? = nil,
        body: String,
        fromProject: String? = nil,
        fromSessionId: String? = nil,
        chainDepth: Int = 0,
        context: String? = nil,
        outputFormat: String? = nil,
        fromMod: String? = nil,
        report: TaskReport? = nil,
        timeout: TimeInterval = 5.0
    ) throws -> PendingMessage {
        guard kind != .task else { throw InboxError.kindNotAllowed(.task) }
        let forOneKind: [(argument: String, owner: MessageKind, isGiven: Bool)] = [
            ("fromMod", .peerNote, fromMod != nil),
            ("report", .completion, report != nil),
            ("context", .peerNote, context != nil),
            ("output_format", .peerNote, outputFormat != nil),
            ("fromProject", .peerNote, fromProject != nil),
            ("fromSessionId", .peerNote, fromSessionId != nil),
            ("chainDepth", .peerNote, chainDepth != 0),
        ]
        if let misplaced = forOneKind.first(where: { $0.isGiven && $0.owner != kind }) {
            throw InboxError.argumentNotForKind(argument: misplaced.argument, belongsTo: misplaced.owner, given: kind)
        }
        guard !LinkCFrame.beginsWithMarker(body) else { throw InboxError.framedBody(field: "message") }
        let context = try Self.senderField(context, field: "context")
        let outputFormat = try Self.senderField(outputFormat, field: "output_format")

        let id = UUID().uuidString
        let prompt: String
        let hashPrompt: String
        switch kind {
        case .completion:
            guard let taskId else { throw InboxError.missingTaskId }
            prompt = LinkCFrame.completionPrompt(taskId: taskId, body: body, report: report, from: from)
            hashPrompt = prompt
        case .notice:
            prompt = "\(LinkCFrame.noticePrefix) \(body)"
            hashPrompt = prompt
        case .peerNote:
            guard LinkCFrame.block("message", body) != nil else { throw InboxError.emptyPeerNote }
            if let fromMod {
                // A note from a mod says so, and offers no reply: a mod cannot answer one.
                prompt = LinkCFrame.modNotePrompt(mod: fromMod, body: body)
                hashPrompt = prompt
                break
            }
            let project = fromProject.map { URL(fileURLWithPath: $0).lastPathComponent }
            // The reply instructions carry this message's own id, so the hash that merges a resend leaves them out.
            hashPrompt = LinkCFrame.peerNotePrompt(from: from, project: project, body: body, context: context,
                                                   outputFormat: outputFormat, replyId: nil, fromSession: fromSessionId)
            prompt = LinkCFrame.peerNotePrompt(from: from, project: project, body: body, context: context,
                                               outputFormat: outputFormat, replyId: String(id.prefix(8)), fromSession: fromSessionId)
        case .command:
            prompt = body
            hashPrompt = prompt
        case .task:
            throw InboxError.kindNotAllowed(.task)
        }

        // The sender's full folder, session and reply depth tell two senders of one text apart: a
        // merged duplicate would hand the second sender the first's id, and its reply the wrong session.
        // A message with none of them (every local one) hashes exactly as it always did.
        var hashMaterial = hashPrompt
        if fromProject != nil || fromSessionId != nil || chainDepth != 0 {
            hashMaterial += "\n[origin project=\(fromProject ?? "") session=\(fromSessionId ?? "") depth=\(chainDepth)]"
        }
        let hash = LinkCFrame.contentHash(from: from, to: to, kind: kind, prompt: hashMaterial)
        return try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            let dedupeCutoff = Date().addingTimeInterval(-24 * 3600)
            if let existing = inbox.messages.first(where: {
                $0.contentHash == hash && $0.fromAgent == from && $0.toAgent == to && $0.createdAt >= dedupeCutoff
                    && $0.status == .queued && $0.toSessionId == toSessionId
                    && $0.fromProject == fromProject && $0.fromSessionId == fromSessionId && $0.chainDepth == chainDepth
            }) {
                return existing
            }
            let message = PendingMessage(
                id: id,
                fromAgent: from,
                toAgent: to,
                prompt: prompt,
                claimedFiles: [],
                status: .queued,
                kind: kind,
                taskId: taskId,
                contentHash: hash,
                toSessionId: toSessionId,
                fromProject: fromProject,
                fromSessionId: fromSessionId,
                chainDepth: chainDepth
            )
            inbox.messages.append(message)
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
            return message
        }
    }

    /// Inserts a copy of an already-framed message for cross-project forwarding (spec §5.5).
    /// Returns false when the same contentHash was received or enqueued in the last 24 hours.
    @discardableResult
    public func receiveForwarded(_ message: PendingMessage, timeout: TimeInterval = 5.0) throws -> Bool {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            let dedupeCutoff = Date().addingTimeInterval(-24 * 3600)
            if inbox.messages.contains(where: {
                $0.contentHash == message.contentHash && $0.fromAgent == message.fromAgent
                    && $0.toAgent == message.toAgent && $0.createdAt >= dedupeCutoff
            }) {
                return false
            }
            let copy = PendingMessage(
                fromAgent: message.fromAgent,
                toAgent: message.toAgent,
                prompt: message.prompt,
                claimedFiles: [],
                status: .queued,
                kind: message.kind,
                taskId: message.taskId,
                contentHash: message.contentHash,
                toSessionId: message.toSessionId
            )
            inbox.messages.append(copy)
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
            return true
        }
    }

    /// Returns pending messages in FIFO order (those with status `.queued`).
    public func fetchPending(timeout: TimeInterval = 5.0) throws -> [PendingMessage] {
        try snapshot(timeout: timeout).messages.filter { $0.status == .queued }
    }

    /// Marks a message as delivered and stamps `deliveredAt`.
    public func markMessageDelivered(id: String, timeout: TimeInterval = 5.0) throws {
        if let error = failureInjector?(id) { throw error }
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let index = inbox.messages.firstIndex(where: { $0.id == id }) else {
                throw LinkCError.server("Message with ID \(id) not found in inbox")
            }
            inbox.messages[index].status = .delivered
            inbox.messages[index].deliveredAt = Date()
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Marks a queued message as failed: it will not be delivered, and leaves the pending queue. A message
    /// in any other state is refused, not overwritten: a delivered one went out, and a failed one is over.
    public func markMessageFailed(id: String, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let index = inbox.messages.firstIndex(where: { $0.id == id }) else {
                throw LinkCError.server("Message with ID \(id) not found in inbox")
            }
            let status = inbox.messages[index].status
            guard status == .queued else {
                throw LinkCError.server("Message with ID \(id) is \(status.rawValue), not queued: only a queued message can be marked failed")
            }
            inbox.messages[index].status = .failed
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Records a rate limit or exhaustion cooldown for an agent kind. A limit is re-detected
    /// from the same terminal output on every relay tick until something actually clears it —
    /// a successful reroute, a person's own intervention, or the cooldown simply expiring — so
    /// this is called far more than once per real limit. If a live cooldown for this agent
    /// already exists, its expiry is kept rather than pushed out to `now + cooldown` again:
    /// overwriting it on every re-record would re-arm the cooldown once a second, forever, and
    /// the agent would never actually clear. Only an expired cooldown is replaced.
    public func recordLimit(
        agent: AgentKind,
        reason: String,
        cooldown: TimeInterval,
        pool: String? = nil,
        timeout: TimeInterval = 5.0
    ) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            let now = Date()
            if let index = inbox.agentLimits.firstIndex(where: { $0.agent == agent && $0.pool == pool }) {
                guard inbox.agentLimits[index].cooldownExpiresAt <= now else {
                    // Still live: nothing to change, so nothing to write.
                    return
                }
                inbox.agentLimits[index] = AgentLimitStatus(
                    agent: agent, reason: reason, limitedAt: now,
                    cooldownExpiresAt: now.addingTimeInterval(cooldown), pool: pool)
            } else {
                inbox.agentLimits.append(AgentLimitStatus(
                    agent: agent, reason: reason, limitedAt: now,
                    cooldownExpiresAt: now.addingTimeInterval(cooldown), pool: pool))
            }
            inbox.updatedAt = now
            try saveUnlocked(inbox)
        }
    }

    /// Pushes a LIVE limit's expiry later — never shorter, and never for an agent with no live
    /// limit at all (nothing to extend). Used once a more accurate expiry becomes known (a real
    /// usage-window reset, or a banner's own stated time) than whatever `recordLimit` first
    /// stored; that first record must still win when it happens to be the later of the two.
    public func extendLimit(agent: AgentKind, until: Date, pool: String? = nil, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            let now = Date()
            guard let index = inbox.agentLimits.firstIndex(where: { $0.agent == agent && $0.pool == pool }) else { return }
            let live = inbox.agentLimits[index]
            guard live.cooldownExpiresAt > now else { return } // nothing live to extend
            guard until > live.cooldownExpiresAt else { return } // never shorten
            inbox.agentLimits[index] = AgentLimitStatus(
                agent: live.agent, reason: live.reason, limitedAt: live.limitedAt,
                cooldownExpiresAt: until, pool: live.pool)
            inbox.updatedAt = now
            try saveUnlocked(inbox)
        }
    }

    /// Removes every live limit of `agent` recorded before `cutoff`, for a limit that better evidence
    /// has since refuted (see `ClaudeLimitEvidence`). Returns what it removed; writes nothing when
    /// there was none. A limit recorded after `cutoff` is newer than the evidence and stays.
    @discardableResult
    public func clearLimits(agent: AgentKind, recordedBefore cutoff: Date, timeout: TimeInterval = 5.0) throws -> [AgentLimitStatus] {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            let now = Date()
            let cleared = inbox.agentLimits.filter {
                $0.agent == agent && $0.cooldownExpiresAt > now && $0.limitedAt < cutoff
            }
            guard !cleared.isEmpty else { return [] }
            inbox.agentLimits.removeAll { limit in cleared.contains(limit) }
            inbox.updatedAt = now
            try saveUnlocked(inbox)
            return cleared
        }
    }

    /// A live limit that applies to `model` for `agent`. A limit applies when its pool is nil
    /// (the whole agent) or equals the model's pool. With no model, any live limit for the agent.
    /// When several apply, the one that ends last.
    public func isAgentLimited(agent: AgentKind, model: String? = nil, timeout: TimeInterval = 5.0) throws -> AgentLimitStatus? {
        let live = try liveLimits(agent: agent, timeout: timeout)
        guard let model else { return Self.latest(live) }
        let pool = ModelPool.pool(of: model, agent: agent)
        return Self.latest(live.filter { $0.pool == nil || $0.pool == pool })
    }

    /// Every live limit on `agent`: one per quota pool for agy, otherwise at most one.
    public func liveLimits(agent: AgentKind, timeout: TimeInterval = 5.0) throws -> [AgentLimitStatus] {
        try snapshot(timeout: timeout).liveLimits(for: agent, now: Date())
    }

    private static func latest(_ limits: [AgentLimitStatus]) -> AgentLimitStatus? {
        limits.max { $0.cooldownExpiresAt < $1.cooldownExpiresAt }
    }

    // MARK: - Task lifecycle

    /// A sender's optional `context` or `outputFormat` as stored: trimmed, and nil when nothing is left.
    /// Refused when it begins with a linkC frame marker, as a prompt or a message body is, so a pasted
    /// linkC message cannot become part of another. `field` is the name the sender knows it by.
    private static func senderField(_ text: String?, field: String) throws -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        guard !LinkCFrame.beginsWithMarker(trimmed) else { throw InboxError.framedBody(field: field) }
        return trimmed
    }

    /// A task's `context` or `outputFormat` as stored: `senderField`, and refused when it is past
    /// `TaskRecord.briefFieldLimit`. `field` is the name the sender knows it by; the refusal for its
    /// length reads it as words ("output format").
    private static func briefField(_ text: String?, field: String) throws -> String? {
        guard let stored = try senderField(text, field: field) else { return nil }
        guard stored.count <= TaskRecord.briefFieldLimit else {
            throw InboxError.briefFieldTooLong(name: field.replacingOccurrences(of: "_", with: " "), count: stored.count)
        }
        return stored
    }

    /// The deepest delegation chain `createTask` takes: a task made by a task made by a task.
    public static let maxHop = 2

    /// What `createTask` refuses in a task's own text, with nothing stored: a prompt that begins with a frame
    /// marker or has no text left once it is made safe to paste, and a `context` or `outputFormat` that begins
    /// with a marker or is past its cap. A caller that would start an agent for the task asks first, so a brief
    /// that cannot be recorded starts nothing. Returns the two fields as they are stored.
    public static func checkedBrief(
        prompt: String, isQuestion: Bool = false, context: String?, outputFormat: String?
    ) throws -> (context: String?, outputFormat: String?) {
        let name = isQuestion ? "question" : "prompt"
        guard !LinkCFrame.beginsWithMarker(prompt) else { throw InboxError.framedBody(field: name) }
        guard LinkCFrame.block("task", prompt) != nil else { throw InboxError.emptyPrompt(field: name) }
        return (try briefField(context, field: "context"), try briefField(outputFormat, field: "output_format"))
    }

    /// Creates a task with an exclusive lease on `files`. A task with a verification starts in
    /// `gating`; linkC delivers it only after confirming its tests fail at base. Given the gate
    /// it already passed (a rerouted copy), it starts `queued` and keeps that gate. Refuses when
    /// another assignee holds an open lease on any of the files unless `force`, or it is the caller's own: one
    /// that passes on part of what it was given is not in its own way. Idempotent for
    /// an identical sender, assignee, role, prompt, context, output format, base and session pin; the same work
    /// pinned to another session is a new task. When an identical open task is returned instead of a new one,
    /// `onReuse` is called with it, so a caller can tell a task it made from one that was already there.
    public func createTask(
        from: AgentKind,
        to: AgentKind,
        fromSessionId: String? = nil,
        targetSessionId: String? = nil,
        tier: ModelTier? = nil,
        model: String? = nil,
        effort: ReasoningEffort? = nil,
        prompt: String,
        files: [String],
        hop: Int = 0,
        force: Bool = false,
        verification: Verification? = nil,
        gate: Verdict? = nil,
        fromProject: String? = nil,
        isQuestion: Bool = false,
        context: String? = nil,
        outputFormat: String? = nil,
        worktreePath: String? = nil,
        role: SessionRole? = nil,
        worktreeOf: String? = nil,
        onReuse: ((TaskRecord) -> Void)? = nil,
        timeout: TimeInterval = 5.0
    ) throws -> TaskRecord {
        guard hop <= Self.maxHop else { throw InboxError.hopLimit(hop) }
        let (context, outputFormat) = try Self.checkedBrief(prompt: prompt, isQuestion: isQuestion, context: context,
                                                            outputFormat: outputFormat)
        if let reason = verification?.validationError { throw InboxError.invalidVerification(reason) }
        if let gate {
            guard let verification else { throw InboxError.invalidVerification("a gate needs a verification") }
            guard gate.passed else { throw InboxError.invalidVerification("the gate did not pass") }
            guard gate.sha == verification.baseSha else { throw InboxError.invalidVerification("gate was not run at base_sha") }
        }

        return try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            let normalized = files.map { ($0 as NSString).standardizingPath }

            if let existing = inbox.tasks.first(where: {
                $0.state.isOpen && $0.toAgent == to && $0.prompt == prompt
                    && $0.verification?.baseSha == verification?.baseSha
                    && $0.targetSessionId == targetSessionId
                    && $0.model == model
                    && $0.isForManager == (role == .manager)
                    && $0.fromProject == fromProject
                    && $0.fromSessionId == fromSessionId
                    && $0.context == context && $0.outputFormat == outputFormat
            }) {
                onReuse?(existing)
                return existing
            }

            if !force && !normalized.isEmpty {
                let own = Self.tasksAbove(fromSessionId, in: inbox.tasks)
                let holders = inbox.tasks.filter { other in
                    other.state.isOpen && other.toAgent != to && !own.contains(other.id)
                        && !Set(other.files).isDisjoint(with: normalized)
                }
                if !holders.isEmpty { throw InboxError.leaseConflict(holders: holders) }
            }

            let task = TaskRecord(
                fromAgent: from, fromSessionId: fromSessionId, tier: tier, model: model, effort: effort,
                toAgent: to,
                prompt: prompt, files: normalized,
                state: verification == nil || gate != nil ? .queued : .gating, hop: hop,
                verification: verification, gate: gate, targetSessionId: targetSessionId,
                fromProject: fromProject, isQuestion: isQuestion,
                context: context, outputFormat: outputFormat, worktreePath: worktreePath,
                role: role, worktreeOf: worktreeOf
            )
            inbox.tasks.append(task)
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
            return task
        }
    }

    /// The open tasks `session` works under: those it holds, and those the sessions that delegated them hold.
    private static func tasksAbove(_ session: String?, in tasks: [TaskRecord]) -> Set<String> {
        var found: Set<String> = []
        var holders = Set([session].compactMap { $0 })
        while !holders.isEmpty {
            let held = tasks.filter { task in
                task.state.isOpen && !found.contains(task.id) && task.assigneeSessionId.map(holders.contains) == true
            }
            found.formUnion(held.map(\.id))
            holders = Set(held.compactMap(\.fromSessionId))
        }
        return found
    }

    public func recordSent(_ sent: SentTask, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            inbox.sentTasks.removeAll { $0.taskId == sent.taskId }
            inbox.sentTasks.append(sent)
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Points the record of a sent task at its reroute copy, keeping the project, the asking session and
    /// the time it was sent. False, and nothing written, when no record names `taskId`.
    @discardableResult
    public func replaceSent(taskId: String, with newTaskId: String, toAgent: AgentKind? = nil, timeout: TimeInterval = 5.0) throws -> Bool {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            inbox.sentTasks.removeAll { $0.taskId == newTaskId }
            guard let index = inbox.sentTasks.firstIndex(where: { $0.taskId == taskId }) else { return false }
            let old = inbox.sentTasks[index]
            // A copy is a new task, open again: what was seen of the old one does not carry over.
            inbox.sentTasks[index] = SentTask(
                taskId: newTaskId, project: old.project, fromSessionId: old.fromSessionId, createdAt: old.createdAt,
                fromAgent: old.fromAgent, toAgent: toAgent ?? old.toAgent, open: true,
                replaced: (old.replaced ?? []) + [old.taskId]
            )
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
            return true
        }
    }

    /// Records that the cancelled task `taskId` was rerouted to the task `copyId`, so a message addressed to the
    /// original can say where its work went. Throws when no task has that id.
    public func markRerouted(taskId: String, to copyId: String, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let index = inbox.tasks.firstIndex(where: { $0.id == taskId }) else { throw InboxError.taskNotFound(taskId) }
            inbox.tasks[index].reroutedTo = copyId
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Notes that the task `taskId` has ended, or that its report has gone home. False, and nothing written, when
    /// no record names it or it is not open.
    @discardableResult
    public func markSentClosed(taskId: String, timeout: TimeInterval = 5.0) throws -> Bool {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let index = inbox.sentTasks.firstIndex(where: { $0.taskId == taskId }),
                  inbox.sentTasks[index].open == true else { return false }
            inbox.sentTasks[index].open = false
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
            return true
        }
    }

    /// What `markSentLost` did.
    public enum SentLoss: Equatable, Sendable {
        /// Marked lost, and its delegator was told through a completion notice.
        case told
        /// Marked lost, but the record names no agents, so no notice can be addressed.
        case unaddressed
        /// Marked lost by an earlier call: nothing was done.
        case alreadyLost
        /// The task is not open, so nothing was lost with its folder: nothing was done.
        case closed
        /// No record names the task.
        case noRecord
    }

    /// Marks the task `taskId` lost, because the folder it was sent to is gone, and queues a completion notice
    /// with `body` for the agent that delegated it: the line linkC types into that agent's session, as for a
    /// task that failed. Done under one lock, so a task is told once however often the sweep asks.
    public func markSentLost(taskId: String, body: String, timeout: TimeInterval = 5.0) throws -> SentLoss {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let index = inbox.sentTasks.firstIndex(where: { $0.taskId == taskId }) else { return .noRecord }
            let sent = inbox.sentTasks[index]
            guard sent.lostAt == nil else { return .alreadyLost }
            // A task that finished left nothing in its folder that was lost with it.
            guard sent.isOpen else { return .closed }
            inbox.sentTasks[index].lostAt = Date()
            let outcome: SentLoss
            if let delegator = sent.fromAgent, let worker = sent.toAgent {
                appendCompletion(to: &inbox, taskId: taskId, from: worker, to: delegator, report: nil, body: body)
                outcome = .told
            } else {
                outcome = .unaddressed
            }
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
            return outcome
        }
    }

    public func sentTask(matching prefix: String, timeout: TimeInterval = 5.0) throws -> SentTask? {
        let sent = try snapshot(timeout: timeout).sentTasks
        if let exact = sent.first(where: { $0.taskId == prefix }) { return exact }
        guard prefix.count >= Self.minimumTaskIdPrefix else { return nil }
        let lower = prefix.lowercased()
        let matches = sent.filter { $0.taskId.lowercased().hasPrefix(lower) }
        guard matches.count <= 1 else {
            throw InboxError.ambiguousTaskId(prefix: prefix, matches: matches.map(\.taskId))
        }
        return matches.first
    }

    /// The record that once stood for the task `idOrPrefix` names, and that task's full id, when a reroute made the
    /// record follow its copy.
    public func sentTaskReplaced(matching idOrPrefix: String, timeout: TimeInterval = 5.0) throws -> (pointer: SentTask, originalId: String)? {
        let pairs = try snapshot(timeout: timeout).sentTasks.flatMap { record in
            (record.replaced ?? []).map { (pointer: record, originalId: $0) }
        }
        if let exact = pairs.first(where: { $0.originalId == idOrPrefix }) { return exact }
        guard idOrPrefix.count >= Self.minimumTaskIdPrefix else { return nil }
        let lower = idOrPrefix.lowercased()
        let matches = pairs.filter { $0.originalId.lowercased().hasPrefix(lower) }
        guard matches.count <= 1 else {
            throw InboxError.ambiguousTaskId(prefix: idOrPrefix, matches: matches.map(\.originalId))
        }
        return matches.first
    }

    public func sentTasks(timeout: TimeInterval = 5.0) throws -> [SentTask] {
        try snapshot(timeout: timeout).sentTasks
    }

    public func dropSent(taskId: String, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            inbox.sentTasks.removeAll { $0.taskId == taskId }
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    public func task(id: String, timeout: TimeInterval = 5.0) throws -> TaskRecord? {
        if let error = failureInjector?(id) { throw error }
        return try snapshot(timeout: timeout).tasks.first { $0.id == id }
    }

    /// The shortest id prefix `task(matching:)` accepts — the length of `TaskRecord.shortId`.
    static let minimumTaskIdPrefix = 8

    /// The task whose id is `idOrPrefix`, or the one task whose id begins with it, ignoring case.
    /// A prefix shorter than `minimumTaskIdPrefix` matches nothing. Throws when several tasks match.
    public func task(matching idOrPrefix: String, timeout: TimeInterval = 5.0) throws -> TaskRecord? {
        let tasks = try snapshot(timeout: timeout).tasks
        if let exact = tasks.first(where: { $0.id == idOrPrefix }) { return exact }
        guard idOrPrefix.count >= Self.minimumTaskIdPrefix else { return nil }
        let prefix = idOrPrefix.lowercased()
        let matches = tasks.filter { $0.id.lowercased().hasPrefix(prefix) }
        guard matches.count <= 1 else {
            throw InboxError.ambiguousTaskId(prefix: idOrPrefix, matches: matches.map(\.id))
        }
        return matches.first
    }

    /// The message whose id is `idOrPrefix`, or the one message whose id begins with it, ignoring case.
    /// Same prefix rules as `task(matching:)`.
    public func message(matching idOrPrefix: String, timeout: TimeInterval = 5.0) throws -> PendingMessage? {
        let messages = try snapshot(timeout: timeout).messages
        if let exact = messages.first(where: { $0.id == idOrPrefix }) { return exact }
        guard idOrPrefix.count >= Self.minimumTaskIdPrefix else { return nil }
        let prefix = idOrPrefix.lowercased()
        let matches = messages.filter { $0.id.lowercased().hasPrefix(prefix) }
        guard matches.count <= 1 else {
            throw InboxError.ambiguousMessageId(prefix: idOrPrefix, matches: matches.map(\.id))
        }
        return matches.first
    }

    /// Open tasks, oldest first. `agent == nil` returns all; otherwise tasks assigned to `agent`.
    public func openTasks(for agent: AgentKind? = nil, timeout: TimeInterval = 5.0) throws -> [TaskRecord] {
        try snapshot(timeout: timeout).tasks
            .filter { $0.state.isOpen && (agent == nil || $0.toAgent == agent) }
            .sorted { $0.createdAt < $1.createdAt }
    }

    /// Open tasks whose lease overlaps `files`, optionally ignoring a given assignee.
    public func leaseHolders(for files: [String], excludingAssignee: AgentKind? = nil, timeout: TimeInterval = 5.0) throws -> [TaskRecord] {
        let normalized = Set(files.map { ($0 as NSString).standardizingPath })
        return try snapshot(timeout: timeout).tasks.filter { task in
            task.state.isOpen
                && (excludingAssignee == nil || task.toAgent != excludingAssignee)
                && !Set(task.files).isDisjoint(with: normalized)
        }
    }

    public func markTaskDelivered(taskId: String, sessionId: String, timeout: TimeInterval = 5.0) throws {
        try transition(taskId: taskId, to: .delivered, timeout: timeout) { task in
            task.assigneeSessionId = sessionId
            task.deliveredAt = Date()
        }
    }

    public func markTaskStarted(taskId: String, timeout: TimeInterval = 5.0) throws {
        try transition(taskId: taskId, to: .started, timeout: timeout) { task in
            let now = Date()
            task.startedAt = now
            // Never shorter than it was: an older linkC may have dropped the role that made it long.
            task.leaseExpiresAt = max(task.leaseExpiresAt, now.addingTimeInterval(task.leaseSpan))
        }
    }

    public func cancelTask(taskId: String, reason: String, timeout: TimeInterval = 5.0) throws {
        try transition(taskId: taskId, to: .cancelled, timeout: timeout) { task in
            task.cancelReason = reason
            task.finishedAt = Date()
        }
    }

    /// The worker's report: `delivered | started → reported`. Enqueues nothing — the relay
    /// settles the task and tells the delegator. Extends the lease so a late report cannot
    /// expire while it waits for its verdict.
    public func reportTask(taskId: String, report: TaskReport, timeout: TimeInterval = 5.0) throws {
        let summary = report.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !summary.isEmpty else { throw InboxError.emptySummary }
        guard summary.count <= TaskReport.summaryLimit else { throw InboxError.summaryTooLong(count: summary.count) }
        // The summary is pasted into the delegator, so it is held to the same rule as any text that reaches an agent.
        guard !LinkCFrame.beginsWithMarker(summary) else { throw InboxError.framedBody(field: "summary") }
        guard report.status == "done" || report.status == "failed" else { throw InboxError.invalidReportStatus(report.status) }
        try transition(taskId: taskId, timeout: timeout, target: { task in
            if task.verification != nil && report.status == "done" && report.sha == nil { throw InboxError.shaRequired }
            return .reported
        }, mutate: { task in
            task.report = report
            task.leaseExpiresAt = max(task.leaseExpiresAt, Date().addingTimeInterval(task.leaseSpan))
        })
    }

    /// Records the gate: `gating → queued` when the tests failed at base, else `→ cancelled`.
    public func resolveGate(taskId: String, verdict: Verdict, timeout: TimeInterval = 5.0) throws {
        let next: TaskState = verdict.passed ? .queued : .cancelled
        try transition(taskId: taskId, timeout: timeout, target: { task in
            guard task.state == .gating else { throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: next) }
            return next
        }, mutate: { task in
            task.gate = verdict
            task.verificationHeldBy = nil
            if verdict.passed {
                task.queuedAt = Date()
            } else {
                task.cancelReason = verdict.reason
                task.finishedAt = Date()
            }
        })
    }

    /// linkC's verdict on a verified task: `reported → done | failed`.
    public func adjudicate(taskId: String, verdict: Verdict, timeout: TimeInterval = 5.0) throws {
        let next: TaskState = verdict.passed ? .done : .failed
        try transition(taskId: taskId, timeout: timeout, target: { task in
            guard task.state == .reported else { throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: next) }
            guard task.verification != nil else { throw InboxError.notVerified(taskId) }
            return next
        }, mutate: { task in
            task.verdict = verdict
            task.verificationHeldBy = nil
            task.finishedAt = Date()
        })
    }

    /// Settles an unverified task on the worker's word: `reported → done | failed`.
    public func acceptUnverified(taskId: String, timeout: TimeInterval = 5.0) throws {
        try transition(taskId: taskId, timeout: timeout, target: { task in
            let next: TaskState = task.report?.status == "done" ? .done : .failed
            guard task.state == .reported else { throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: next) }
            guard task.verification == nil else { throw InboxError.verificationPresent(taskId) }
            return next
        }, mutate: { task in
            task.finishedAt = Date()
        })
    }

    /// linkC failing a task whose assignee can no longer report (its session ended).
    public func failTask(taskId: String, reason: String, timeout: TimeInterval = 5.0) throws {
        try transition(taskId: taskId, timeout: timeout, target: { task in
            guard task.state == .delivered || task.state == .started || task.state == .queued else {
                throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: .failed)
            }
            return .failed
        }, mutate: { task in
            task.cancelReason = reason
            task.finishedAt = Date()
        })
    }

    /// Records a request to close the session that carried `taskId`, for linkC's relay pass to
    /// decide. Refused, and nothing written, when the tasks alone rule it out (see
    /// `CloseRequest.refusal`). A pending request from the same side is returned as it is; any
    /// other replaces the one there.
    public func requestClose(
        taskId: String, by requester: CloseRequest.Requester, timeout: TimeInterval = 5.0
    ) throws -> CloseRequest {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            if let reason = CloseRequest.refusal(for: inbox.tasks[idx], among: inbox.tasks, sent: inbox.sentTasks) {
                throw InboxError.closeRefused(reason)
            }
            if let existing = inbox.tasks[idx].closeRequest, existing.isPending, existing.by == requester {
                return existing
            }
            let request = CloseRequest(by: requester)
            inbox.tasks[idx].closeRequest = request
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
            return request
        }
    }

    /// Records what linkC did with the pending request on `taskId`. A request that is not pending
    /// (answered already, or none) is left as it is.
    public func resolveCloseRequest(
        taskId: String, outcome: CloseRequest.Outcome, timeout: TimeInterval = 5.0
    ) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            guard var request = inbox.tasks[idx].closeRequest, request.isPending else { return }
            switch outcome {
            case .closed(let at): request.closedAt = at
            case .refused(let reason): request.refusal = reason
            }
            inbox.tasks[idx].closeRequest = request
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    public func expireTask(taskId: String, reason: String, timeout: TimeInterval = 5.0) throws {
        try transition(taskId: taskId, to: .expired, timeout: timeout) { task in
            task.cancelReason = reason
            task.finishedAt = Date()
        }
    }

    // MARK: - Combined transition + notify

    /// Expires a task and enqueues the delegator's outcome message as a single locked write.
    /// See `transitionAndNotify` — a lock timeout here can no longer land the state change while
    /// losing the message, the way two separate calls could.
    public func expireTaskAndNotify(taskId: String, reason: String, notifyBody: String, timeout: TimeInterval = 5.0) throws {
        try transitionAndNotify(taskId: taskId, timeout: timeout, target: { _ in .expired }, mutate: { task in
            task.cancelReason = reason
            task.finishedAt = Date()
        }, notifyBody: notifyBody)
    }

    /// Fails a task and enqueues the delegator's outcome message as a single locked write.
    public func failTaskAndNotify(taskId: String, reason: String, notifyBody: String, timeout: TimeInterval = 5.0) throws {
        try transitionAndNotify(taskId: taskId, timeout: timeout, target: { task in
            guard task.state == .delivered || task.state == .started || task.state == .queued else {
                throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: .failed)
            }
            return .failed
        }, mutate: { task in
            task.cancelReason = reason
            task.finishedAt = Date()
        }, notifyBody: notifyBody)
    }

    /// Records a gate verdict and enqueues the delegator's outcome message as a single locked
    /// write.
    public func resolveGateAndNotify(taskId: String, verdict: Verdict, notifyBody: String, timeout: TimeInterval = 5.0) throws {
        let next: TaskState = verdict.passed ? .queued : .cancelled
        try transitionAndNotify(taskId: taskId, timeout: timeout, target: { task in
            guard task.state == .gating else { throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: next) }
            return next
        }, mutate: { task in
            task.gate = verdict
            task.verificationHeldBy = nil
            if verdict.passed {
                task.queuedAt = Date()
            } else {
                task.cancelReason = verdict.reason
                task.finishedAt = Date()
            }
        }, notifyBody: notifyBody)
    }

    /// Records linkC's verdict on a verified task and enqueues the delegator's outcome message
    /// as a single locked write.
    public func adjudicateAndNotify(taskId: String, verdict: Verdict, notifyBody: String, timeout: TimeInterval = 5.0) throws {
        let next: TaskState = verdict.passed ? .done : .failed
        try transitionAndNotify(taskId: taskId, timeout: timeout, target: { task in
            guard task.state == .reported else { throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: next) }
            guard task.verification != nil else { throw InboxError.notVerified(taskId) }
            return next
        }, mutate: { task in
            task.verdict = verdict
            task.verificationHeldBy = nil
            task.finishedAt = Date()
        }, notifyBody: notifyBody)
    }

    /// Settles an unverified task on the worker's word and enqueues the delegator's outcome
    /// message as a single locked write.
    public func acceptUnverifiedAndNotify(taskId: String, notifyBody: String, timeout: TimeInterval = 5.0) throws {
        try transitionAndNotify(taskId: taskId, timeout: timeout, target: { task in
            let next: TaskState = task.report?.status == "done" ? .done : .failed
            guard task.state == .reported else { throw InboxError.illegalTransition(taskId: taskId, from: task.state, to: next) }
            guard task.verification == nil else { throw InboxError.verificationPresent(taskId) }
            return next
        }, mutate: { task in
            task.finishedAt = Date()
        }, notifyBody: notifyBody)
    }

    /// Transitions a task and appends the delegator's completion message (the `notifyBody` outcome
    /// line, with the worker's summary under it when the task has a report) under the
    /// *same* locked write. The relay used to make this transition, then separately call
    /// `enqueue` to send the delegator's message — two lock acquisitions, so a timeout on the
    /// second one could drop the message even though the state change it describes had already
    /// committed, with nothing left to retry it (the task was already closed). Folding both into
    /// one `withFileLock` call removes that window: either the whole write lands, or neither
    /// half does and the task stays in its prior (open) state, so the next tick retries the
    /// transition and its notification together.
    private func transitionAndNotify(
        taskId: String,
        timeout: TimeInterval,
        target: (TaskRecord) throws -> TaskState,
        mutate: (inout TaskRecord) -> Void,
        notifyBody: String
    ) throws {
        if let error = failureInjector?(taskId) { throw error }
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            let current = inbox.tasks[idx].state
            let next = try target(inbox.tasks[idx])
            guard current.canTransition(to: next) else {
                throw InboxError.illegalTransition(taskId: taskId, from: current, to: next)
            }
            inbox.tasks[idx].state = next
            mutate(&inbox.tasks[idx])
            inbox.updatedAt = Date()
            appendCompletion(to: &inbox, task: inbox.tasks[idx], body: notifyBody)
            try saveUnlocked(inbox)
        }
    }

    /// Appends a `.completion` message for `task`, applying the same framing and 24h dedupe rule
    /// as `enqueue(kind: .completion)`. Used only from inside a region already holding the file
    /// lock — `enqueue` itself cannot be called there without deadlocking on the same lock.
    private func appendCompletion(to inbox: inout Inbox, task: TaskRecord, body: String) {
        appendCompletion(to: &inbox, taskId: task.id, from: task.toAgent, to: task.fromAgent, report: task.report, body: body)
    }

    private func appendCompletion(
        to inbox: inout Inbox, taskId: String, from worker: AgentKind, to delegator: AgentKind, report: TaskReport?, body: String
    ) {
        let prompt = LinkCFrame.completionPrompt(taskId: taskId, body: body, report: report, from: worker)
        let hash = LinkCFrame.contentHash(from: worker, to: delegator, kind: .completion, prompt: prompt)
        let dedupeCutoff = Date().addingTimeInterval(-24 * 3600)
        let alreadyQueued = inbox.messages.contains {
            $0.contentHash == hash && $0.fromAgent == worker && $0.toAgent == delegator
                && $0.createdAt >= dedupeCutoff && $0.status == .queued
        }
        guard !alreadyQueued else { return }
        inbox.messages.append(PendingMessage(
            fromAgent: worker, toAgent: delegator, prompt: prompt,
            kind: .completion, taskId: taskId, contentHash: hash
        ))
    }

    public func markUnreportedTurnEndNotified(taskId: String, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            inbox.tasks[idx].unreportedTurnEndNotified = true
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Records when the assignee was nudged after a turn that ended without a report. One locked
    /// read-modify-write, like the turn-end mark above.
    public func markUnreportedTurnEndNudged(taskId: String, at date: Date, timeout: TimeInterval = 5.0) throws {
        if let error = failureInjector?(taskId) { throw error }
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            inbox.tasks[idx].unreportedTurnEndNudgedAt = date
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Records who holds the repository while this task's verification waits for it, or clears it (`nil`)
    /// when the run starts. One locked read-modify-write, like the marks above.
    public func setVerificationHeldBy(taskId: String, _ holder: String?, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            inbox.tasks[idx].verificationHeldBy = holder
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Records that the delegator was told this task looks stuck, or clears it (`at: nil`) when
    /// the task moves again. One locked read-modify-write, like the turn-end mark above.
    public func setStuckNotified(taskId: String, at date: Date?, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            inbox.tasks[idx].stuckNotifiedAt = date
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    /// Enqueues the delegator's stuck notice and stamps `stuckNotifiedAt` as a single locked
    /// write. `watchStuckTasks` used to call `enqueue` (via `echo`) and then `setStuckNotified` as
    /// two separate lock acquisitions; if the lock was contended between the two, the phase could
    /// return early with the notice already queued but the mark still nil, and the next tick would
    /// send the same line again. Reuses `appendCompletion` — the same private helper
    /// `transitionAndNotify` uses — so the message's shape (kind, taskId, framing, content hash,
    /// ordering) is identical to what `echo`/`enqueue(kind: .completion)` produce.
    public func notifyStuck(taskId: String, body: String, at date: Date, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            inbox.tasks[idx].stuckNotifiedAt = date
            inbox.updatedAt = Date()
            appendCompletion(to: &inbox, task: inbox.tasks[idx], body: body)
            try saveUnlocked(inbox)
        }
    }

    /// Tells the delegator of `taskId` something about it, in the line linkC types into the delegator's
    /// terminal (the one an outcome is told in). A notice is never typed, so a delegator that does not read
    /// its inbox would not hear it. The task's state does not change, and it may already have ended: a task
    /// moved off a limited worker is cancelled, and its delegator is told where the work went.
    public func tellDelegator(taskId: String, body: String, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let task = inbox.tasks.first(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            appendCompletion(to: &inbox, task: task, body: body)
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }

    private func transition(
        taskId: String,
        to next: TaskState,
        timeout: TimeInterval,
        mutate: (inout TaskRecord) -> Void
    ) throws {
        try transition(taskId: taskId, timeout: timeout, target: { _ in next }, mutate: mutate)
    }

    /// `target` runs under the lock with the current record; it validates and names the next state.
    private func transition(
        taskId: String,
        timeout: TimeInterval,
        target: (TaskRecord) throws -> TaskState,
        mutate: (inout TaskRecord) -> Void
    ) throws {
        try withFileLock(timeout: timeout) {
            var inbox = try loadUnlocked()
            guard let idx = inbox.tasks.firstIndex(where: { $0.id == taskId }) else {
                throw InboxError.taskNotFound(taskId)
            }
            let current = inbox.tasks[idx].state
            let next = try target(inbox.tasks[idx])
            guard current.canTransition(to: next) else {
                throw InboxError.illegalTransition(taskId: taskId, from: current, to: next)
            }
            inbox.tasks[idx].state = next
            mutate(&inbox.tasks[idx])
            inbox.updatedAt = Date()
            try saveUnlocked(inbox)
        }
    }
}
