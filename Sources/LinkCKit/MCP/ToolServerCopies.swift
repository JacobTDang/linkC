import Darwin
import Foundation

/// A process, told apart from a later one that got its number.
struct RunningProcess: Equatable, Sendable {
    let pid: pid_t
    var started: MCPWorkspaceRegistry.ProcessStart

    init(pid: pid_t, started: MCPWorkspaceRegistry.ProcessStart) {
        self.pid = pid
        self.started = started
    }

    init?(_ pid: pid_t) {
        guard let started = MCPWorkspaceRegistry.startTime(of: pid) else { return nil }
        self.init(pid: pid, started: started)
    }

    var isRunning: Bool { MCPWorkspaceRegistry.startTime(of: pid) == started }
}

/// One session's copy of one of the user's tool servers.
struct ToolServerCopy: Equatable, Sendable {
    let name: String
    let sessionId: String
    /// The process the agent started: the server, or linkC's stand-in for it.
    var process: RunningProcess
    let isStandIn: Bool
    /// Every process under it; under a stand-in, that is the server.
    let below: [RunningProcess]
    /// Bytes, all its processes together.
    let memory: UInt64

    /// A stand-in waits with nothing under it until the server is called.
    var isRunning: Bool { !isStandIn || !below.isEmpty }
}

/// The copies of the user's tool servers in linkC's Claude sessions, found by how each process was started. A process
/// that matches no server, or more than one, is left out, so it is neither counted nor stopped.
enum ToolServerCopies {
    struct Session: Sendable {
        let id: String
        /// The terminal's own process.
        let pid: pid_t
        /// linkC started Claude in it, so with no agent found beneath, `pid` is Claude.
        let isAgent: Bool
    }

    /// The Claude processes of a session. Only what they start themselves can be a tool server: a command Claude runs
    /// is started by a shell between them.
    static func agents(of session: Session) -> [pid_t] {
        if let agent = ProcessSnooper.detectAgent(ofProcess: session.pid) { return agent == .claude ? [session.pid] : [] }
        let found = ProcessSnooper.agentProcesses(inProcessTreeOf: session.pid)
        if found.isEmpty, session.isAgent, session.pid > 0 { return [session.pid] }
        return found.filter { $0.agent == .claude }.map(\.pid)
    }

    static func read(sessions: [Session], servers: [String: OnDemandConfig.Server]) -> [ToolServerCopy] {
        sessions.flatMap { session in
            agents(of: session).flatMap(ProcessSnooper.childPids(of:)).compactMap { copy($0, of: session.id, servers) }
        }
    }

    private static func copy(_ pid: pid_t, of sessionId: String, _ servers: [String: OnDemandConfig.Server]) -> ToolServerCopy? {
        // The start is read first: were the number reused in between, the two would not belong together, and
        // stopping compares the start again.
        guard let process = RunningProcess(pid), let buffer = ProcessSnooper.procArgs2Buffer(for: pid),
              let arguments = ProcessSnooper.arguments(inBuffer: buffer) else { return nil }
        let path = ProcessSnooper.cString(in: buffer, startingAt: MemoryLayout<Int32>.size).value
        let standIn = standInName(arguments)
        let names = standIn.map { [$0] } ?? servers.filter { isServer($0.value, path: path, arguments: arguments) }.map(\.key)
        guard names.count == 1, let name = names.first, servers[name] != nil else { return nil }
        let below = descendants(of: pid)
        return ToolServerCopy(name: name, sessionId: sessionId, process: process, isStandIn: standIn != nil, below: below,
                              memory: ([process] + below).reduce(0) { $0 + (ProcessSnooper.usage(of: $1.pid)?.ri_phys_footprint ?? 0) })
    }

    private static func descendants(of pid: pid_t) -> [RunningProcess] {
        ProcessSnooper.childPids(of: pid).flatMap { child in
            (RunningProcess(child).map { [$0] } ?? []) + descendants(of: child)
        }
    }

    /// The server a stand-in was started for.
    static func standInName(_ arguments: [String]) -> String? {
        guard let first = arguments.first, (first as NSString).lastPathComponent == "linkc-mcp" else { return nil }
        return OnDemandServerRun.request(in: arguments)?.name
    }

    /// Whether a process started from `path` with `arguments` is `server`: its last arguments are the server's, and the
    /// word before them is its command. That holds for a script too, which its interpreter is given.
    static func isServer(_ server: OnDemandConfig.Server, path: String, arguments: [String]) -> Bool {
        if (server.command as NSString).lastPathComponent == "npx" {
            // npx becomes `npm exec`, and writes that as one title over its arguments.
            let title = (["npm", "exec"] + server.args.filter { $0 != "-y" && $0 != "--yes" }).joined(separator: " ")
            return arguments.first == title
        }
        guard arguments.count > server.args.count, Array(arguments.suffix(server.args.count)) == server.args else { return false }
        let head = arguments.dropLast(server.args.count)
        // An interpreter can give itself another name as it starts; the path it was started from can keep the old one.
        let names = [head.last].compactMap { $0 } + (head.count == 1 ? [path] : [])
        return names.contains { programName($0) == programName(server.command) }
    }

    /// `python3.14`, `python3` and `Python` are one program.
    private static func programName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent.lowercased()
        let bare = name.replacing(/[0-9.]+$/, with: "")
        return bare.isEmpty ? name : bare
    }

    /// Stops `copies` and waits up to `timeout` seconds for them to end. Returns how many did. A stand-in is asked to stop its
    /// server and stays itself, so the server's next call starts it again.
    static func stop(_ copies: [ToolServerCopy], timeout: TimeInterval) -> Int {
        for copy in copies {
            if copy.isStandIn {
                send(OnDemandServerRun.closeSignal, to: copy.process)
            } else {
                for process in [copy.process] + copy.below { send(SIGTERM, to: process) }
            }
        }
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let left = copies.count { copy in
                (copy.isStandIn ? copy.below : [copy.process] + copy.below).contains(where: \.isRunning)
            }
            if left == 0 || Date() >= deadline { return copies.count - left }
            usleep(50_000)
        }
    }

    /// A process that ended, or whose number is another's now, gets nothing.
    private static func send(_ signal: Int32, to process: RunningProcess) {
        guard process.isRunning, kill(process.pid, signal) != 0, errno != ESRCH else { return }
        NSLog("[linkC] tool servers: could not signal process %d — %@", process.pid, String(cString: strerror(errno)))
    }
}
