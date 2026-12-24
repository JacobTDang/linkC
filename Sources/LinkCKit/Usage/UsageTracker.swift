import Foundation
import Observation

/// Live usage state for the panel, composed from the pure pieces: per-session token and dollar
/// totals (from each session's own transcript). Fed by hook events; a timer while the panel is
/// visible keeps it fresh between events.
@MainActor
@Observable
public final class UsageTracker {
    public struct SessionUsage: Equatable, Sendable {
        public let totalTokens: Int
        /// Approximate dollars; excludes messages from models missing in the pricing table.
        public let cost: Double
        public let hasUnpricedTokens: Bool
    }

    /// One reader per session, so a session that is resumed reads its transcript from the start.
    private var sessionReaders: [String: TranscriptTailReader] = [:]
    private var sessionPaths: [String: String] = [:]
    private var accumulators: [String: Accumulator] = [:]
    /// The messages each session's total holds: a message has a line per content block, each with the
    /// usage of the whole message, and a replaced transcript can repeat some.
    @ObservationIgnored private var countedMessages: [String: Set<String>] = [:]
    /// The reads of what each session's transcripts hold before their ends, see `readEarlier`.
    @ObservationIgnored private(set) var earlierReads: [String: [Task<Void, Never>]] = [:]
    private var agentAssemblers: [String: AgentAssembler] = [:]
    private var activities: [String: CurrentActivity] = [:]
    private var titles: [String: String] = [:]
    /// The messages the user sent in each session, for the rail beside its terminal.
    private var prompts: [String: PromptTimeline] = [:]
    /// Each session's running subagents' own transcripts, by the spawning tool_use id.
    private var subagentFiles: [String: [String: String]] = [:]
    /// When each running subagent's own transcript was last written, as of the last refresh, by the
    /// spawning tool_use id. A run with no transcript yet has none.
    private var subagentGrowth: [String: [String: Date]] = [:]
    /// The step each running subagent's own transcript is on, by the spawning tool_use id.
    private var subagentActivities: [String: [String: CurrentActivity]] = [:]
    /// One reader per session, so unbinding a session drops its subagents' offsets too.
    private var subagentReaders: [String: TranscriptTailReader] = [:]
    /// The parent and subagent transcript identities last read successfully. A hook event often
    /// arrives without another byte having reached JSONL; in that case a stat is enough.
    private var sessionStamps: [String: FileStamp] = [:]
    private var subagentStamps: [String: [String: FileStamp]] = [:]
    /// What each session's `subagents` folder was last found to hold.
    private var subagentFolders: [String: SubagentFolder] = [:]
    /// Each session's meta files and subagents folder already said to be unreadable, so each is said
    /// once. A folder's go when it does, and a session's with the session.
    private var unreadableMeta: [String: Set<String>] = [:]
    /// Transcript read failures already reported for each session. A successful later read clears
    /// its path, so a new failure is news rather than being hidden forever.
    private var unreadableTranscripts: [String: Set<String>] = [:]

    /// How long a subagent run still counts as running without a sign of life: its own transcript
    /// growing or, where it has none, its spawn. Past it the run is stale and counts for nothing.
    nonisolated public static let subagentStaleAfter: TimeInterval = 10 * 60

    private let log: (String) -> Void

    public init(log: @escaping (String) -> Void = { NSLog("[linkC] %@", $0) }) {
        self.log = log
    }

    // MARK: - Per session

    public func bind(sessionId: String, transcriptPath: String) {
        if sessionPaths[sessionId] != transcriptPath {
            sessionStamps[sessionId] = nil
            prompts[sessionId] = nil // another conversation
        }
        sessionPaths[sessionId] = transcriptPath
    }

    public func refreshSession(_ sessionId: String) {
        guard let path = sessionPaths[sessionId] else { return }
        var acc = accumulators[sessionId] ?? Accumulator()
        var agents = agentAssemblers[sessionId] ?? AgentAssembler()
        var activity = activities[sessionId]
        var timeline = prompts[sessionId] ?? PromptTimeline()
        var hasNewPrompts = false
        var title: String?
        var parentStamp = sessionStamps[sessionId]
        let reader = sessionReaders[sessionId] ?? TranscriptTailReader()
        sessionReaders[sessionId] = reader
        let parent = changedLines(at: path, reader: reader, previous: &parentStamp, of: sessionId, kind: "session",
                                  firstReadTailCap: Self.firstRead)
        sessionStamps[sessionId] = parentStamp
        for line in parent.lines {
            if let usage = TranscriptUsage.parseLine(line), isUncounted(usage, in: sessionId) {
                acc.add(usage)
            }
            if let named = ClaudeTitle.parse(line) {
                title = named
            }
            // One decode feeds both event consumers (TranscriptUsage keeps its own
            // pricing-critical parser — see TranscriptLine's doc comment).
            if let decoded = TranscriptLine.decode(line) {
                let events = AgentEvents.events(from: decoded)
                if !events.isEmpty { agents.feed(events) }
                activity = ActivityEvents.apply(decoded, to: activity)
                if timeline.add(decoded) { hasNewPrompts = true }
            }
        }
        if hasNewPrompts { prompts[sessionId] = timeline }
        if accumulators[sessionId] != acc { accumulators[sessionId] = acc }
        refreshSubagents(sessionId, transcriptPath: path, agents: &agents)
        if agentAssemblers[sessionId] != agents { agentAssemblers[sessionId] = agents }
        if activities[sessionId] != activity { activities[sessionId] = activity }
        if let title, titles[sessionId] != title { titles[sessionId] = title }
        if parent.skipped > 0 { readEarlier(sessionId, path: path, upTo: parent.skipped, forTitle: title == nil) }
    }

    /// Whether `usage` is of a message the session's total does not hold yet; from now on it does.
    private func isUncounted(_ usage: MessageUsage, in sessionId: String) -> Bool {
        guard let id = usage.messageId else { return true }
        return countedMessages[sessionId, default: []].insert(id).inserted
    }

    /// Adds what the first `end` bytes of a transcript hold to its session, off the main thread. Its end, already
    /// read, says what the session is doing now; the total needs the rest, and so does the title when the end names
    /// none: one the session has by then is of a transcript it followed before, and stays only if this one has none.
    private func readEarlier(_ sessionId: String, path: String, upTo end: UInt64, forTitle: Bool) {
        let titleBefore = titles[sessionId]
        earlierReads[sessionId, default: []].append(Task { [weak self] in
            do {
                let earlier = try await TranscriptHistory.read(path: path, upTo: end)
                // Cancelled with its session, whose id can belong to another by now.
                guard let self, !Task.isCancelled else { return }
                var acc = accumulators[sessionId] ?? Accumulator()
                for usage in earlier.usages where isUncounted(usage, in: sessionId) { acc.add(usage) }
                accumulators[sessionId] = acc
                if sessionPaths[sessionId] == path, !earlier.prompts.marks.isEmpty {
                    prompts[sessionId, default: PromptTimeline()].prepend(earlier.prompts)
                }
                // Unless it was named while this was read.
                if forTitle, let title = earlier.title, titles[sessionId] == titleBefore { titles[sessionId] = title }
            } catch is CancellationError {
                return
            } catch {
                self?.reportTranscript(error, file: path, sessionId: sessionId, kind: "session")
            }
        })
    }

    /// Follows each running subagent's own transcript, `<session>/subagents/agent-<id>.jsonl`, found
    /// by the `agent-<id>.meta.json` beside it that names the spawning tool_use. A teammate's meta file
    /// names none: its spawn's result gave its id. Followed past their end are teammates, which work
    /// again when written to, and runs the sweep ended, which may not have been over.
    private func refreshSubagents(_ sessionId: String, transcriptPath: String, agents: inout AgentAssembler) {
        let running = agents.runs.filter { $0.isRunning || $0.endedBySweep || $0.teammateAgentId != nil }.map(\.id)
        var files = (subagentFiles[sessionId] ?? [:]).filter { running.contains($0.key) }
        var steps = (subagentActivities[sessionId] ?? [:]).filter { running.contains($0.key) }
        var growth = (subagentGrowth[sessionId] ?? [:]).filter { running.contains($0.key) }
        var stamps = (subagentStamps[sessionId] ?? [:]).filter { running.contains($0.key) }
        let folder = ((transcriptPath as NSString).deletingPathExtension as NSString).appendingPathComponent("subagents")
        for run in agents.runs {
            guard let agentId = run.teammateAgentId, files[run.id] == nil else { continue }
            // The id is a file name here: one that is a path is not followed.
            guard !agentId.contains("/") else { continue }
            files[run.id] = (folder as NSString).appendingPathComponent("agent-\(agentId).jsonl")
        }
        if running.contains(where: { files[$0] == nil }) {
            var known = subagentFolders[sessionId] ?? SubagentFolder()
            scanSubagentFolder(folder, of: sessionId, into: &known)
            subagentFolders[sessionId] = known
            for (name, toolUseId) in known.toolUseIds {
                guard let toolUseId, running.contains(toolUseId) else { continue }
                files[toolUseId] = (folder as NSString).appendingPathComponent(String(name.dropLast(".meta.json".count)) + ".jsonl")
            }
        }
        let reader = subagentReaders[sessionId] ?? TranscriptTailReader()
        subagentReaders[sessionId] = reader
        for (toolUseId, file) in files {
            var step = steps[toolUseId]
            var stamp = stamps[toolUseId]
            let read = changedLines(
                at: file, reader: reader, previous: &stamp, of: sessionId,
                kind: "subagent", firstReadTailCap: Self.firstRead
            )
            stamps[toolUseId] = stamp
            for line in read.lines {
                if let decoded = TranscriptLine.decode(line) {
                    step = ActivityEvents.apply(decoded, to: step, includingSidechain: true)
                    if let turn = TeammateTurn.of(decoded) { agents.setTurn(turn, ofTeammate: toolUseId) }
                }
            }
            steps[toolUseId] = step
            if read.changed, let written = stamp?.modificationDate {
                growth[toolUseId] = written
                agents.reopenIfWritten(toolUseId, at: written)
            }
        }
        if subagentFiles[sessionId] != files { subagentFiles[sessionId] = files }
        if subagentGrowth[sessionId] != growth { subagentGrowth[sessionId] = growth }
        if subagentActivities[sessionId] != steps { subagentActivities[sessionId] = steps }
        subagentStamps[sessionId] = stamps
    }

    /// Reads only after the file identity changes, and from the start of a file that has taken the
    /// place of the one read before. A stamp is remembered only after a successful
    /// read, so a permission or I/O failure is reported and retried on the next refresh.
    private func changedLines(
        at file: String,
        reader: TranscriptTailReader,
        previous: inout FileStamp?,
        of sessionId: String,
        kind: String,
        firstReadTailCap: Int? = nil
    ) -> (lines: [String], skipped: UInt64, changed: Bool) {
        let stamp: FileStamp?
        do {
            stamp = try FileStamp.of(file)
        } catch {
            reportTranscript(error, file: file, sessionId: sessionId, kind: kind)
            return ([], 0, false)
        }
        guard stamp != previous else { return ([], 0, false) }
        guard let stamp else {
            previous = nil
            reader.startOver(at: file)
            unreadableTranscripts[sessionId]?.remove(file)
            return ([], 0, true)
        }
        if let previous, previous.inode != stamp.inode { reader.startOver(at: file) }
        do {
            let read = try reader.readNewLinesReportingErrors(at: file, firstReadTailCap: firstReadTailCap)
            previous = stamp
            unreadableTranscripts[sessionId]?.remove(file)
            return (read.lines, read.skipped, true)
        } catch {
            reportTranscript(error, file: file, sessionId: sessionId, kind: kind)
            return ([], 0, false)
        }
    }

    private func reportTranscript(_ error: Error, file: String, sessionId: String, kind: String) {
        if unreadableTranscripts[sessionId, default: []].insert(file).inserted {
            log("a \(kind) transcript \(file) could not be read — \(error)")
        }
    }

    private struct SubagentMeta: Decodable {
        let toolUseId: String?
    }

    /// A session's `subagents` folder as last read: a folder can hold hundreds of meta files, and
    /// every hook event looks for a running subagent's while it has none.
    private struct SubagentFolder {
        /// The folder's modification time when it was last listed; it moves when a file is added.
        var listedAt: Date?
        /// The tool_use each meta file names, by file name; nil for one that names none. A meta file
        /// names its spawn when it is made, so each is decoded once.
        var toolUseIds: [String: String?] = [:]
        /// Meta files that could not be decoded, perhaps caught half written: decoded again each time.
        var unreadable: Set<String> = []
    }

    /// Lists the folder when its modification time has moved since the last listing, then decodes the
    /// meta files not decoded yet. A meta file that cannot be read is said once, until its folder
    /// goes: what is known of a folder that is gone, and what was said of it, goes with it.
    private func scanSubagentFolder(_ folder: String, of sessionId: String, into known: inout SubagentFolder) {
        do {
            // Before the listing: a file added after it moves the time again.
            let modified = try FileManager.default.attributesOfItem(atPath: folder)[.modificationDate] as? Date
            if modified == nil || modified != known.listedAt {
                let names = try FileManager.default.contentsOfDirectory(atPath: folder)
                known.listedAt = modified
                known.unreadable.formUnion(names.filter { $0.hasSuffix(".meta.json") && known.toolUseIds[$0] == nil })
            }
        } catch CocoaError.fileReadNoSuchFile {
            // No subagent has written its files yet, or the folder is gone with its files.
            known = SubagentFolder()
            unreadableMeta[sessionId] = nil
        } catch {
            if unreadableMeta[sessionId, default: []].insert(folder).inserted {
                log("a session's subagents folder \(folder) could not be read — \(error)")
            }
        }
        for name in known.unreadable {
            let meta = (folder as NSString).appendingPathComponent(name)
            do {
                let decoded = try JSONDecoder().decode(SubagentMeta.self, from: Data(contentsOf: URL(fileURLWithPath: meta)))
                known.toolUseIds[name] = .some(decoded.toolUseId)
                known.unreadable.remove(name)
            } catch {
                if unreadableMeta[sessionId, default: []].insert(meta).inserted {
                    log("a subagent's meta file \(meta) could not be read — \(error)")
                }
            }
        }
    }

    /// The session's running subagents, oldest first, each by the name it was spawned with and the
    /// step its own transcript is on (nil before it has taken one).
    public func sessionSubagentSteps(_ sessionId: String, now: Date = Date()) -> [KnownProject.OpenSession.Subagent] {
        let steps = subagentActivities[sessionId] ?? [:]
        return runningAgents(sessionId, now: now).map { run in
            KnownProject.OpenSession.Subagent(name: run.description, step: steps[run.id]?.label)
        }
    }

    /// The session's running subagents with all that is known of each, oldest first; nil when linkC has no
    /// transcript of the session to tell from.
    public func sessionSubagentRuns(_ sessionId: String, now: Date = Date()) -> [SessionSubagent]? {
        guard sessionPaths[sessionId] != nil else { return nil }
        let steps = subagentActivities[sessionId] ?? [:]
        let growth = subagentGrowth[sessionId] ?? [:]
        return runningAgents(sessionId, now: now).map { run in
            SessionSubagent(id: run.id, name: run.name, title: run.description, type: run.type, step: steps[run.id]?.label,
                            startedAt: run.startedAt, activeAt: growth[run.id])
        }
    }

    /// The session's subagent runs, oldest first — spawns and completions from the same
    /// transcript tail that feeds usage.
    public func sessionAgents(_ sessionId: String) -> [AgentRun] {
        agentAssemblers[sessionId]?.runs ?? []
    }

    /// The session's subagent runs that count as running at `now`: unended, and not stale. A run is
    /// stale once `subagentStaleAfter` has passed since its own transcript last grew, or since its
    /// spawn when it has no transcript: a spawn that never completes (a subagent that crashed, or a
    /// resumed conversation whose transcript holds a spawn with no completion) is not running forever.
    private func runningAgents(_ sessionId: String, now: Date) -> [AgentRun] {
        sessionAgents(sessionId).filter { $0.isRunning && staleSince($0, of: sessionId) > now }
    }

    /// The session's agents worth showing: everything running, plus completions from the last minute, for finished
    /// work lingers briefly, then folds away. Swept runs stay hidden (they are phantoms) unless a later real
    /// completion clears the flag and brings them back.
    public func visibleAgents(_ sessionId: String, now: Date = Date()) -> [AgentRun] {
        let running = Set(runningAgents(sessionId, now: now).map(\.id))
        return sessionAgents(sessionId).filter { run in
            running.contains(run.id) || (!run.endedBySweep && (run.endedAt.map { now.timeIntervalSince($0) < 60 } ?? false))
        }
    }

    /// The most of a session's or a subagent's transcript its first read takes, in bytes. What it is doing is near
    /// the end, and a long one runs past 100 MB. A session's first read finds a long one only when a conversation is
    /// resumed, which no subagent spawned before then outlives; `readEarlier` counts the rest.
    nonisolated static let firstRead = 1 << 20

    /// The moment the unended `run` goes stale.
    private func staleSince(_ run: AgentRun, of sessionId: String) -> Date {
        (subagentGrowth[sessionId]?[run.id] ?? run.startedAt).addingTimeInterval(Self.subagentStaleAfter)
    }

    /// How many subagents the session runs now: what every view reads to show a session at work after
    /// its own turn ended. Zero once they complete, go stale, or a turn boundary sweeps them.
    public func runningSubagents(_ sessionId: String, now: Date = Date()) -> Int {
        runningAgents(sessionId, now: now).count
    }

    /// When the session's subagents last stopped counting, or nil while one still counts or none ever
    /// ran: the moment `runningSubagents` reached zero, by a completion, a sweep, or a run going stale.
    /// The worker reaper counts a worker's idle time from it.
    public func subagentsEndedAt(_ sessionId: String, now: Date = Date()) -> Date? {
        let runs = sessionAgents(sessionId)
        guard runningAgents(sessionId, now: now).isEmpty else { return nil }
        return runs.map { $0.endedAt ?? staleSince($0, of: sessionId) }.max()
    }

    /// The turn-boundary reset for ALL per-turn transient state: still-running agent runs
    /// are ended (anything "running" past a turn boundary is a phantom) and the current
    /// activity is cleared (a new prompt must never open showing the last turn's action).
    public func sweepAgents(_ sessionId: String, at date: Date = Date()) {
        if activities[sessionId] != nil { activities[sessionId] = nil }
        guard var agents = agentAssemblers[sessionId] else { return }
        agents.endAllRunning(at: date)
        if agentAssemblers[sessionId] != agents { agentAssemblers[sessionId] = agents }
    }

    /// The session's current action ("$ swift test", "✎ PanelView.swift"), nil while idle
    /// or between tools.
    public func sessionActivity(_ sessionId: String) -> String? {
        activities[sessionId]?.label
    }

    /// The conversation's own name — the latest `ai-title` line in its transcript — or nil
    /// before it has been named.
    public func sessionTitle(_ sessionId: String) -> String? {
        titles[sessionId]
    }

    /// Drop every per-session dictionary for an ended session — without this, session ids
    /// (fresh UUIDs, never reused) accumulate for the process lifetime and every refresh
    /// sweep keeps re-reading dead transcripts.
    public func unbind(sessionId: String) {
        sessionPaths[sessionId] = nil
        sessionReaders[sessionId] = nil
        accumulators[sessionId] = nil
        countedMessages[sessionId] = nil
        earlierReads.removeValue(forKey: sessionId)?.forEach { $0.cancel() }
        agentAssemblers[sessionId] = nil
        activities[sessionId] = nil
        titles[sessionId] = nil
        prompts[sessionId] = nil
        subagentFiles[sessionId] = nil
        subagentActivities[sessionId] = nil
        subagentGrowth[sessionId] = nil
        subagentReaders[sessionId] = nil
        sessionStamps[sessionId] = nil
        subagentStamps[sessionId] = nil
        subagentFolders[sessionId] = nil
        unreadableMeta[sessionId] = nil
        unreadableTranscripts[sessionId] = nil
    }

    /// The messages the user sent in the session's conversation, oldest first.
    public func sessionPrompts(_ sessionId: String) -> [PromptMark] {
        prompts[sessionId]?.marks ?? []
    }

    public func sessionUsage(_ sessionId: String) -> SessionUsage? {
        guard let acc = accumulators[sessionId], acc.totalTokens > 0 else { return nil }
        return acc.snapshot
    }

    public func refreshAllSessions() {
        for id in sessionPaths.keys { refreshSession(id) }
    }

    // MARK: - Accumulation

    private struct Accumulator: Equatable {
        var totalTokens = 0
        var cost = 0.0
        var hasUnpricedTokens = false

        mutating func add(_ usage: MessageUsage) {
            totalTokens += usage.totalTokens
            if let messageCost = ModelPricing.cost(of: usage) {
                cost += messageCost
            } else {
                hasUnpricedTokens = true
            }
        }

        var snapshot: SessionUsage {
            SessionUsage(
                totalTokens: totalTokens,
                cost: cost,
                hasUnpricedTokens: hasUnpricedTokens
            )
        }
    }
}
