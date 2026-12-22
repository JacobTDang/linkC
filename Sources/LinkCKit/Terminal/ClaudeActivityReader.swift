import Foundation

/// What an agent is doing, as the agent itself reports it.
public struct TerminalAgentActivity: Equatable, Sendable {
    public enum State: String, Equatable, Sendable {
        /// Claude's `busy`: a turn, or work it started, is running.
        case working = "busy"
        case idle
        /// A dialog, a permission or a question is waiting on you.
        case waiting
    }

    public let state: State
    /// What it waits for, in Claude's words ("dialog open"); nil when it is not waiting or does not say.
    public let waitingFor: String?
    /// When it entered this state.
    public let since: Date

    /// Whether an agent of the session, a subagent included, waits for your answer. A picker you opened
    /// yourself (`/model`) waits too, but asks nothing: Claude calls it "dialog open".
    var asksUser: Bool { state == .waiting && waitingFor != "dialog open" }

    public init(state: State, waitingFor: String?, since: Date) {
        self.state = state
        self.waitingFor = waitingFor
        self.since = since
    }
}

/// Reads the status Claude Code keeps for each of its running processes, one `<pid>.json` in
/// `~/.claude/sessions`, for a Claude linkC launched or one running under a terminal's shell. Claude writes `status`
/// (`busy`, `idle`, `waiting`), `waitingFor` and `statusUpdatedAt` (milliseconds) whenever its state
/// moves. linkC only reads the file.
public final class ClaudeActivityReader {
    /// How many parents up from a Claude process its terminal's shell may be: a wrapper script, `npx`.
    static let maxDepth = 8

    private let directory: URL
    private let parentPid: (pid_t) -> pid_t?
    private let startTime: (pid_t) -> Date?
    private let log: (String) -> Void
    /// What has been logged, so a bad file is reported once, not every second.
    private var reported: Set<String> = []

    public init(
        directory: URL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/sessions", isDirectory: true),
        parentPid: @escaping (pid_t) -> pid_t? = { ProcessSnooper.parentPid(of: $0) },
        startTime: @escaping (pid_t) -> Date? = { pid in
            ProcessSnooper.startTime(of: pid).map { Date(timeIntervalSince1970: TimeInterval($0.seconds)) }
        },
        log: @escaping (String) -> Void = { NSLog("%@", $0) }
    ) {
        self.directory = directory
        self.parentPid = parentPid
        self.startTime = startTime
        self.log = log
    }

    /// The activity of the Claude running under `shellPid`. With several, the one that wants the most
    /// wins (waiting, then working, then idle), then the most recently updated. Nil when none reports, or
    /// its file can't be read (logged). A folder Claude never made reads as nil: Claude has not run here
    /// yet, or is a version that keeps no status.
    public func activity(underShell shellPid: pid_t) -> TerminalAgentActivity? {
        guard shellPid > 0 else { return nil }
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            report("[linkC] could not list Claude's status folder \(directory.path): \(error.localizedDescription)")
            return nil
        }
        var best: TerminalAgentActivity?
        for name in names where name.hasSuffix(".json") {
            guard let pid = pid_t(name.dropLast(".json".count)), runs(pid, under: shellPid),
                  let activity = read(name, pid: pid) else { continue }
            if best.map({ Self.ranks(activity, above: $0) }) ?? true { best = activity }
        }
        return best
    }

    /// The activity of the Claude linkC launched as `pid`: its own report, or, when `pid` is a wrapper script
    /// around Claude, that of the Claude under it. Nil as for `activity(underShell:)`.
    public func activity(ofLaunched pid: pid_t) -> TerminalAgentActivity? {
        guard pid > 0 else { return nil }
        let name = "\(pid).json"
        guard FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else {
            return activity(underShell: pid)
        }
        return read(name, pid: pid)
    }

    private static func ranks(_ a: TerminalAgentActivity, above b: TerminalAgentActivity) -> Bool {
        func weight(_ state: TerminalAgentActivity.State) -> Int {
            switch state {
            case .waiting: return 2
            case .working: return 1
            case .idle: return 0
            }
        }
        if weight(a.state) != weight(b.state) { return weight(a.state) > weight(b.state) }
        return a.since > b.since
    }

    /// `procStart` as Claude writes it: the `ps -o lstart` form ("Thu Dec  3 17:39:36 2026"), in UTC whatever
    /// the machine's time zone. A one-digit day is padded with a second space.
    static func parseProcStart(_ raw: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "EEE MMM d HH:mm:ss yyyy"
        return formatter.date(from: raw.split(separator: " ").joined(separator: " "))
    }

    private func runs(_ pid: pid_t, under shellPid: pid_t) -> Bool {
        var current = pid
        for _ in 0..<Self.maxDepth {
            guard let parent = parentPid(current), parent > 0 else { return false }
            if parent == shellPid { return true }
            current = parent
        }
        return false
    }

    private func read(_ name: String, pid: pid_t) -> TerminalAgentActivity? {
        let url = directory.appendingPathComponent(name)
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        } catch {
            report("[linkC] could not read Claude's status file \(url.path): \(error.localizedDescription)")
            return nil
        }
        guard let fields = object as? [String: Any] else {
            report("[linkC] Claude's status file \(url.path) is not an object")
            return nil
        }
        guard (fields["pid"] as? NSNumber)?.int32Value == pid else {
            report("[linkC] Claude's status file \(url.path) names another pid")
            return nil
        }
        // A file left behind by a Claude that died, whose pid a later process reuses: the process running
        // now started at another time.
        if let raw = fields["procStart"] as? String {
            guard let written = Self.parseProcStart(raw) else {
                report("[linkC] Claude's status file \(url.path) has a start time linkC can't read: \(raw)")
                return nil
            }
            // A process that exited since the folder was listed has no start time: nothing to report.
            guard let started = startTime(pid) else { return nil }
            guard abs(started.timeIntervalSince(written)) < 2 else {
                report("[linkC] Claude's status file \(url.path) is for a process that started at \(raw) UTC, "
                       + "not pid \(pid), which started at \(started)")
                return nil
            }
        }
        guard let raw = fields["status"] as? String else {
            report("[linkC] Claude's status file \(url.path) has no status")
            return nil
        }
        guard let state = TerminalAgentActivity.State(rawValue: raw) else {
            report("[linkC] Claude's status file \(url.path) has a status linkC does not know: \(raw)")
            return nil
        }
        guard let stamp = fields["statusUpdatedAt"] as? NSNumber else {
            report("[linkC] Claude's status file \(url.path) has no statusUpdatedAt")
            return nil
        }
        let since = Date(timeIntervalSince1970: stamp.doubleValue / 1000)
        return TerminalAgentActivity(state: state, waitingFor: state == .waiting ? fields["waitingFor"] as? String : nil,
                                     since: since)
    }

    private func report(_ line: String) {
        if reported.insert(line).inserted { log(line) }
    }
}
