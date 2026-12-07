import Foundation
import Darwin

/// Thread-safe and process-safe storage manager for `.linkc/blackboard.json`.
/// Employs Darwin `flock(fd, LOCK_EX)` advisory locking and atomic temporary file replacement.
public final class BlackboardStore: Sendable {
    public let workspaceRoot: String

    /// The wall clock `heartbeat` measures its refresh and prune ages against: the timestamps in
    /// the file are wall-clock. Only tests replace it.
    private let clock: @Sendable () -> Date

    /// The clock `HeartbeatSchedule` counts real time on, unmoved by a change of the date. Only
    /// tests replace it.
    private let monotonicClock: @Sendable () -> ContinuousClock.Instant

    public init(workspaceRoot: String) {
        self.workspaceRoot = (workspaceRoot as NSString).standardizingPath
        self.clock = Date.init
        self.monotonicClock = { ContinuousClock.now }
    }

    init(
        workspaceRoot: String,
        now: @escaping @Sendable () -> Date,
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant
    ) {
        self.workspaceRoot = (workspaceRoot as NSString).standardizingPath
        self.clock = now
        self.monotonicClock = monotonicNow
    }

    private var linkcDirectory: URL {
        URL(fileURLWithPath: workspaceRoot, isDirectory: true).appendingPathComponent(".linkc", isDirectory: true)
    }

    var blackboardURL: URL {
        linkcDirectory.appendingPathComponent("blackboard.json")
    }

    private var lockURL: URL {
        linkcDirectory.appendingPathComponent(".blackboard.lock")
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
            throw LinkCError.server("Failed to open blackboard lock file at \(lockURL.path)")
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
                        throw LinkCError.lockTimeout("Timed out acquiring blackboard lock after \(timeout)s at \(lockURL.path)")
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

    /// Loads the blackboard from disk without locking. Internal use inside locked regions or read-only checks.
    private func loadUnlocked() throws -> Blackboard {
        let fm = FileManager.default
        guard fm.fileExists(atPath: blackboardURL.path) else {
            return Blackboard(projectPath: workspaceRoot)
        }
        StateFileReadCounter.shared.record(path: blackboardURL.path)
        let data = try Data(contentsOf: blackboardURL)
        do {
            return try decoder.decode(Blackboard.self, from: data)
        } catch {
            // Never substitute an empty board. Every mutation here is load-modify-save, and the
            // app heartbeats once a second per session: returning empty would overwrite the file
            // and lose every shared note in it. A missing file is legitimately empty (handled
            // above); an unreadable one is a problem the caller must see. Logged at most once per
            // (path, mtime) — unguarded, this fired on every heartbeat, every session, once a
            // second, for as long as the file stayed corrupt.
            let mtime = (try? fm.attributesOfItem(atPath: blackboardURL.path))?[.modificationDate] as? Date
            if LoggedFailureTracker.shared.shouldLog(path: blackboardURL.path, mtime: mtime) {
                NSLog("linkC: blackboard.json at %@ is unreadable — %@", blackboardURL.path, String(describing: error))
            }
            throw error
        }
    }

    /// Saves the blackboard atomically via a temporary file without locking. Internal use inside locked regions.
    /// Forgets every heartbeat schedule for this file (see `HeartbeatSchedule`) unless the save is
    /// a heartbeat's own, which reschedules the pid it is for.
    private func saveUnlocked(_ board: Blackboard, ownHeartbeat: Bool = false) throws {
        if !ownHeartbeat { HeartbeatSchedule.shared.forget(path: blackboardURL.path) }
        try ensureDirectoryExists()
        let data = try encoder.encode(board)
        let tmpURL = linkcDirectory.appendingPathComponent("blackboard.tmp.\(UUID().uuidString)")
        try data.write(to: tmpURL, options: .atomic)
        guard rename(tmpURL.path, blackboardURL.path) == 0 else {
            let failure = errno
            throw LinkCError.server("Failed to rename \(tmpURL.path) to \(blackboardURL.path): errno \(failure)")
        }
        sweepStaleTempFiles()
    }

    /// Deletes `.linkc/blackboard.tmp.*` siblings older than an hour. A crash between the temp
    /// write above and its rename leaves one of these behind forever — nothing else ever
    /// revisits them. Piggybacks on every successful save rather than adding a timer; a failed
    /// removal here is dropped on purpose, not masked: the file is inert (never read by
    /// `loadUnlocked`) and the next successful save tries the sweep again.
    private func sweepStaleTempFiles() {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: linkcDirectory, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for url in entries where url.lastPathComponent.hasPrefix("blackboard.tmp.") {
            guard let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified < cutoff else { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// Public load acquiring lock.
    public func load(timeout: TimeInterval = 5.0) throws -> Blackboard {
        try withFileLock(timeout: timeout) {
            try loadUnlocked()
        }
    }

    /// Public raw save for testing or explicit writes.
    public func saveRaw(_ board: Blackboard, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            try saveUnlocked(board)
        }
    }

    /// Broadcasts an agent's current intent, updates heartbeats, and checks for conflicting files.
    public func broadcastIntent(
        agentKind: AgentKind,
        pid: pid_t,
        goal: String,
        files: [String],
        status: String = "working",
        timeout: TimeInterval = 5.0
    ) throws -> [CollisionWarning] {
        try withFileLock(timeout: timeout) {
            var board = try loadUnlocked()
            pruneStaleUnlocked(&board, olderThan: Self.staleAgentAge)

            let normalizedClaimed = files.map { ($0 as NSString).standardizingPath }

            // Check conflicts against other active agents
            var warnings: [CollisionWarning] = []
            for other in board.activeAgents where other.pid != pid {
                let overlap = other.claimedFiles.filter { normalizedClaimed.contains($0) }
                if !overlap.isEmpty {
                    warnings.append(
                        CollisionWarning(
                            conflictingAgent: other.agentKind,
                            pid: other.pid,
                            conflictingFiles: overlap,
                            goal: other.goal
                        )
                    )
                }
            }

            // Update or insert this agent's record
            let agentId = "agent-\(agentKind.rawValue)-\(pid)"
            if let idx = board.activeAgents.firstIndex(where: { $0.pid == pid }) {
                board.activeAgents[idx].goal = goal
                board.activeAgents[idx].claimedFiles = normalizedClaimed
                board.activeAgents[idx].lastHeartbeat = Date()
                board.activeAgents[idx].status = status
            } else {
                let record = AgentRecord(
                    agentId: agentId,
                    agentKind: agentKind,
                    pid: pid,
                    goal: goal,
                    claimedFiles: normalizedClaimed,
                    lastHeartbeat: Date(),
                    status: status
                )
                board.activeAgents.append(record)
            }

            board.updatedAt = Date()
            board.recentEvents.insert(
                BlackboardEvent(
                    timestamp: Date(),
                    agentKind: agentKind,
                    action: "broadcast_intent",
                    details: "\(goal) [files: \(files.count)]"
                ),
                at: 0
            )
            if board.recentEvents.count > 50 {
                board.recentEvents = Array(board.recentEvents.prefix(50))
            }

            try saveUnlocked(board)
            return warnings
        }
    }

    /// Checks if files conflict with any other currently active agent.
    public func checkConflicts(files: [String], excludingPid: pid_t? = nil, timeout: TimeInterval = 5.0) throws -> [CollisionWarning] {
        try withFileLock(timeout: timeout) {
            var board = try loadUnlocked()
            pruneStaleUnlocked(&board, olderThan: Self.staleAgentAge)

            let normalized = files.map { ($0 as NSString).standardizingPath }
            var warnings: [CollisionWarning] = []

            for other in board.activeAgents {
                if let excludingPid, other.pid == excludingPid { continue }
                let overlap = other.claimedFiles.filter { normalized.contains($0) }
                if !overlap.isEmpty {
                    warnings.append(
                        CollisionWarning(
                            conflictingAgent: other.agentKind,
                            pid: other.pid,
                            conflictingFiles: overlap,
                            goal: other.goal
                        )
                    )
                }
            }
            return warnings
        }
    }

    /// Posts a shared note to the blackboard.
    public func postNote(
        authorAgent: AgentKind,
        title: String,
        content: String,
        tags: [String] = [],
        timeout: TimeInterval = 5.0
    ) throws -> SharedNote {
        try withFileLock(timeout: timeout) {
            var board = try loadUnlocked()
            let note = SharedNote(
                authorAgent: authorAgent,
                title: title,
                content: content,
                createdAt: Date(),
                tags: tags
            )
            board.sharedNotes.insert(note, at: 0)
            if board.sharedNotes.count > 100 {
                board.sharedNotes = Array(board.sharedNotes.prefix(100))
            }
            board.updatedAt = Date()
            board.recentEvents.insert(
                BlackboardEvent(
                    timestamp: Date(),
                    agentKind: authorAgent,
                    action: "post_note",
                    details: title
                ),
                at: 0
            )
            try saveUnlocked(board)
            return note
        }
    }

    /// Returns the complete project context, pruning stale agents first.
    public func getProjectContext(timeout: TimeInterval = 5.0) throws -> Blackboard {
        try withFileLock(timeout: timeout) {
            var board = try loadUnlocked()
            let beforeCount = board.activeAgents.count
            pruneStaleUnlocked(&board, olderThan: Self.staleAgentAge)
            if board.activeAgents.count != beforeCount {
                try saveUnlocked(board)
            }
            return board
        }
    }

    /// The project context as `getProjectContext` returns it, for reading another project's folder:
    /// nothing is written there. Stale agents are dropped from the returned copy only, and no lock
    /// file or folder is created (a save replaces the file atomically, so a reader never sees half).
    public func readProjectContext() throws -> Blackboard {
        var board = try loadUnlocked()
        pruneStaleUnlocked(&board, olderThan: Self.staleAgentAge)
        return board
    }

    /// How long an agent record may go without a beat before any call that reads the board prunes it.
    public static let staleAgentAge: TimeInterval = 15 * 60

    /// Takes the record of the agent running as `pid` off the board, for an agent known to have ended: it
    /// would otherwise stay listed until it went stale. Nothing is written when `pid` has no record.
    public func removeAgent(pid: pid_t, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var board = try loadUnlocked()
            let before = board.activeAgents.count
            board.activeAgents.removeAll { $0.pid == pid }
            guard board.activeAgents.count != before else { return }
            board.updatedAt = Date()
            try saveUnlocked(board)
        }
    }

    /// How stale a record must be before a heartbeat rewrites it. Presence only has to outlive the
    /// 15-minute prune, and rewriting the board on every heartbeat — once a second per agent plus
    /// once per MCP call — showed every agent that had read the file a diff on each edit.
    public static let heartbeatRefreshInterval: TimeInterval = 5 * 60

    /// Refreshes presence for `pid`. Inserts an idle record when none exists; never overwrites
    /// an existing goal or claimed files.
    ///
    /// Touches the file only when something is due, which `HeartbeatSchedule` remembers in memory:
    /// this pid has no record yet, its record has gone `heartbeatRefreshInterval` without a beat,
    /// or another agent's record is about to pass `staleAgentAge`. A record another process adds
    /// later is fresh when added, so it cannot go stale before this pid's own refresh reads the
    /// board again. A due heartbeat still reads and writes under the lock, so it builds on what
    /// other processes wrote. One consequence: a record deleted from outside is re-inserted at the
    /// next refresh, not the next second.
    public func heartbeat(agentKind: AgentKind, pid: pid_t, timeout: TimeInterval = 5.0) throws {
        let path = blackboardURL.path
        guard HeartbeatSchedule.shared.isDue(path: path, pid: pid, now: monotonicClock()) else { return }
        try withFileLock(timeout: timeout) {
            var board = try loadUnlocked()
            let now = clock()
            let countBeforePrune = board.activeAgents.count
            pruneStaleUnlocked(&board, olderThan: Self.staleAgentAge, now: now)
            var changed = board.activeAgents.count != countBeforePrune
            if let idx = board.activeAgents.firstIndex(where: { $0.pid == pid }) {
                if now.timeIntervalSince(board.activeAgents[idx].lastHeartbeat) >= Self.heartbeatRefreshInterval {
                    board.activeAgents[idx].lastHeartbeat = now
                    changed = true
                }
            } else {
                board.activeAgents.append(
                    AgentRecord(
                        agentId: "agent-\(agentKind.rawValue)-\(pid)",
                        agentKind: agentKind,
                        pid: pid,
                        goal: "(idle)",
                        claimedFiles: [],
                        lastHeartbeat: now,
                        status: "active"
                    )
                )
                changed = true
            }
            if changed {
                board.updatedAt = now
                try saveUnlocked(board, ownHeartbeat: true)
            }
            HeartbeatSchedule.shared.schedule(
                path: path, pid: pid,
                after: secondsUntilNextHeartbeat(in: board, for: pid, now: now),
                now: monotonicClock()
            )
        }
    }

    /// How long from `now` until a heartbeat for `pid` has anything to do: its own record's
    /// refresh, or the first other record to pass `staleAgentAge`. Never more than one refresh
    /// interval: with the date right, this pid's own record is never further from its refresh than
    /// that, and after the date was set back the board holds timestamps in the future, which must
    /// not push the next read out with them.
    private func secondsUntilNextHeartbeat(in board: Blackboard, for pid: pid_t, now: Date) -> TimeInterval {
        let earliest = board.activeAgents.reduce(Self.heartbeatRefreshInterval) { earliest, agent in
            let interval = agent.pid == pid ? Self.heartbeatRefreshInterval : Self.staleAgentAge
            return min(earliest, agent.lastHeartbeat.addingTimeInterval(interval).timeIntervalSince(now))
        }
        return max(0, earliest)
    }

    /// Prunes agents whose lastHeartbeat exceeds the threshold.
    public func pruneStale(olderThan: TimeInterval = BlackboardStore.staleAgentAge, timeout: TimeInterval = 5.0) throws {
        try withFileLock(timeout: timeout) {
            var board = try loadUnlocked()
            pruneStaleUnlocked(&board, olderThan: olderThan)
            try saveUnlocked(board)
        }
    }

    private func pruneStaleUnlocked(_ board: inout Blackboard, olderThan: TimeInterval, now: Date = Date()) {
        board.activeAgents.removeAll { now.timeIntervalSince($0.lastHeartbeat) > olderThan }
    }
}
