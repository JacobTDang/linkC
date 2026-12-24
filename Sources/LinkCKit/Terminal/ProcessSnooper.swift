import Foundation
import Darwin

/// Inspects process trees to dynamically detect whether an AI agent CLI is active in a terminal.
public struct ProcessSnooper: Sendable {

    /// Pure matcher: checks if an executable path corresponds to a known AI agent CLI.
    public static func detectAgent(inPath path: String) -> AgentKind? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let lastComponent = (trimmed as NSString).lastPathComponent
        switch lastComponent {
        case "claude", "claude.exe":
            return .claude
        case "agy":
            return .agy
        case "cursor", "cursor-agent":
            return .cursor
        case "codex":
            return .codex
        case "opencode":
            return .opencode
        case "freebuff":
            return .freebuff
        case "kilo", ".kilo":
            // `kilo` is a node script that starts the real binary, `.kilo`, beside it; that binary is
            // the process the kernel names, and its parent is `node`.
            return .kilo
        case "crush":
            return .crush
        case "dsh":
            // The dsh REPL's own process is linkC's CLI, which other agents run too, so only
            // the `dsh` binary itself names the agent.
            return .dsh
        default:
            if trimmed.contains("/claude/versions/") {
                return .claude
            }
            if trimmed.contains("cursor-agent") {
                return .cursor
            }
            return nil
        }
    }

    /// The agent `pid` is, by its executable as the kernel reports it (`proc_pidpath`), else by the
    /// path it was started by: the exec path saved in its `KERN_PROCARGS2` buffer, the first
    /// NUL-terminated string after the leading `Int32` argc. That path is the one given to `exec`, so
    /// an agent started through its link (`/opt/homebrew/bin/claude`) is found even when the real
    /// file has another name or is gone.
    static func detectAgent(ofProcess pid: pid_t) -> AgentKind? {
        guard pid > 0 else { return nil }
        var pathBuffer = [CChar](repeating: 0, count: 4096)
        if proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count)) > 0 {
            let path = pathBuffer.withUnsafeBufferPointer { $0.baseAddress.map { String(cString: $0) } ?? "" }
            if let agent = detectAgent(inPath: path) { return agent }
        }
        guard let buffer = procArgs2Buffer(for: pid) else { return nil }
        return detectAgent(
            inPath: cString(in: buffer, startingAt: MemoryLayout<Int32>.size).value,
            arguments: arguments(inBuffer: buffer) ?? [])
    }

    /// `detectAgent(inPath:)`, and for linkC's own CLI what it was asked to run: `linkc-cli dsh` is the
    /// chat of a DeepSeek terminal, which lives as long as the session. The `dsh` of one run is a node
    /// process that lives only for that run, so the agent a terminal runs is its parent.
    static func detectAgent(inPath path: String, arguments: [String]) -> AgentKind? {
        if let agent = detectAgent(inPath: path) { return agent }
        guard ["linkc", "linkc-cli"].contains((path as NSString).lastPathComponent),
              arguments.count > 1, arguments[1] == "dsh" else { return nil }
        return .dsh
    }

    /// Queries the Darwin kernel for child processes of `ppid` and returns the first detected `AgentKind`.
    /// The agent a terminal runs, whether the terminal's own process IS the agent (linkC launches
    /// agent CLIs directly) or the agent runs beneath it (a shell, a wrapper script).
    public static func detectAgent(atOrUnder pid: pid_t) -> AgentKind? {
        guard pid > 0 else { return nil }
        if let agent = detectAgent(ofProcess: pid) { return agent }
        return detectAgent(inProcessTreeOf: pid)
    }

    public static func detectAgent(inProcessTreeOf ppid: pid_t) -> AgentKind? {
        detectAgentProcess(inProcessTreeOf: ppid)?.agent
    }

    /// The agent running beneath `ppid`, and its process: the first found, each child's subtree searched in turn.
    static func detectAgentProcess(inProcessTreeOf ppid: pid_t) -> (agent: AgentKind, pid: pid_t)? {
        guard ppid > 0 else { return nil }

        var childPids = [pid_t](repeating: 0, count: 64)
        let bytesReturned = proc_listpids(
            UInt32(PROC_PPID_ONLY),
            UInt32(ppid),
            &childPids,
            Int32(MemoryLayout<pid_t>.stride * childPids.count)
        )

        guard bytesReturned > 0 else { return nil }
        let count = Int(bytesReturned) / MemoryLayout<pid_t>.stride

        for i in 0..<count {
            let childPid = childPids[i]
            guard childPid > 0 else { continue }

            if let agent = detectAgent(ofProcess: childPid) {
                return (agent, childPid)
            }
            // Recursively check grandchildren (e.g. wrapper script -> node -> agent)
            if let grandChild = detectAgentProcess(inProcessTreeOf: childPid) {
                return grandChild
            }
        }

        return nil
    }

    /// The files the processes at and under `pid` hold open, as the kernel names them (symlinks
    /// resolved, e.g. `/private/var/…`), sorted. An agent CLI behind a wrapper holds its session
    /// file in a grandchild of the terminal's process, so the whole tree is read, to `maxDepth`
    /// levels. Empty for a process that is gone; a process or file the kernel will not describe
    /// (another user's, one that exits mid-read) is skipped.
    public static func openFilePaths(inProcessTreeOf pid: pid_t, maxDepth: Int = 8) -> [String] {
        guard pid > 0 else { return [] }
        var paths = Set<String>()
        var pending: [(pid: pid_t, depth: Int)] = [(pid, 0)]
        while let (current, depth) = pending.popLast() {
            paths.formUnion(openFilePaths(ofProcess: current))
            guard depth < maxDepth else { continue }
            pending.append(contentsOf: childPids(of: current).map { ($0, depth + 1) })
        }
        return paths.sorted()
    }

    /// The files one process holds open: `proc_pidinfo(PROC_PIDLISTFDS)`, then each vnode's path by
    /// `proc_pidfdinfo(PROC_PIDFDVNODEPATHINFO)`.
    static func openFilePaths(ofProcess pid: pid_t) -> [String] {
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        // Room for a few opened between the two calls.
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(needed) / stride + 16)
        let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))
        guard got > 0 else { return [] }
        var paths: [String] = []
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !path.isEmpty { paths.append(path) }
        }
        return paths
    }

    /// The pids whose parent is `ppid`.
    static func childPids(of ppid: pid_t) -> [pid_t] {
        var pids = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(ppid), &pids, Int32(MemoryLayout<pid_t>.stride * pids.count))
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    /// Checks if `ppid` has any active running child processes (e.g. running a shell command, tool, compiler, or script).
    public static func hasChildProcesses(of ppid: pid_t) -> Bool {
        guard ppid > 0 else { return false }
        var childPids = [pid_t](repeating: 0, count: 16)
        let bytesReturned = proc_listpids(
            UInt32(PROC_PPID_ONLY),
            UInt32(ppid),
            &childPids,
            Int32(MemoryLayout<pid_t>.stride * childPids.count)
        )
        return bytesReturned > 0
    }

    /// What `pid` has used: processor time, memory, its start. Nil for one the kernel will not describe (another
    /// user's, or gone by now).
    static func usage(of pid: pid_t) -> rusage_info_v4? {
        var usage = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &usage) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
        }
        return result == 0 ? usage : nil
    }

    /// Parent pid via `proc_pidinfo(PROC_PIDTBSDINFO)`. Nil for invalid pids or when the kernel refuses.
    public static func parentPid(of pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// The foreground process group of the terminal `pid` runs in, via
    /// `proc_pidinfo(PROC_PIDTBSDINFO)`. It moves when the terminal's shell starts a command as a
    /// job, or the command ends. Nil for invalid pids, when the kernel refuses, or when `pid` has no
    /// controlling terminal.
    public static func terminalForegroundGroup(of pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size, info.e_tpgid > 0 else { return nil }
        return pid_t(info.e_tpgid)
    }

    /// Whether an agent of `kind` runs beneath the terminal process `pid` and holds the terminal: the terminal's foreground
    /// group is the agent's own, or a group of one of its descendants (an agent may put itself or a child in a group
    /// of its own). A shell takes the terminal back from a job it stops (Ctrl-Z) or sends to the background, yet that
    /// job's process stays in the tree: what is typed then reaches the shell. With several agents beneath the shell,
    /// the one that holds the terminal counts. False with no agent, or when the kernel names no foreground group.
    static func agentHoldsTerminal(of pid: pid_t, kind: AgentKind) -> Bool {
        guard let foreground = terminalForegroundGroup(of: pid) else { return false }
        return agentProcesses(inProcessTreeOf: pid).contains { $0.agent == kind && processTree(of: $0.pid, isIn: foreground) }
    }

    /// Every agent beneath `ppid`, outermost first: a process that is an agent is not searched for more.
    static func agentProcesses(inProcessTreeOf ppid: pid_t) -> [(agent: AgentKind, pid: pid_t)] {
        childPids(of: ppid).flatMap { child -> [(agent: AgentKind, pid: pid_t)] in
            if let agent = detectAgent(ofProcess: child) { return [(agent, child)] }
            return agentProcesses(inProcessTreeOf: child)
        }
    }

    /// Whether `pid`, or a process beneath it, is in process group `group`.
    private static func processTree(of pid: pid_t, isIn group: pid_t) -> Bool {
        getpgid(pid) == group || childPids(of: pid).contains { processTree(of: $0, isIn: group) }
    }

    /// The canonical, symlink-resolved form of `path` via `realpath(3)`. Nil when the path
    /// doesn't exist or the kernel refuses. Unlike `URL.resolvingSymlinksInPath` and
    /// `NSString.resolvingSymlinksInPath`, this never re-strips `/private` off a path the
    /// kernel already resolved — both of those "clean up" `/private/tmp` back to `/tmp`,
    /// which would defeat the comparison this exists for.
    public static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The process's start time via `proc_pidinfo(PROC_PIDTBSDINFO)` — seconds and microseconds
    /// since the epoch. Nil for invalid pids or when the kernel refuses. Used to tell a live pid
    /// from one the system has since reused for an unrelated process: a reused pid has a
    /// different start time.
    public static func startTime(of pid: pid_t) -> (seconds: Int64, micros: Int32)? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return nil }
        return (Int64(info.pbi_start_tvsec), Int32(info.pbi_start_tvusec))
    }

    /// The process's current folder via `proc_pidinfo(PROC_PIDVNODEPATHINFO)`, as the kernel
    /// reports it (symlinks resolved, e.g. `/private/tmp`). Nil for invalid pids or when the
    /// kernel refuses (a process that is gone, or one owned by another user).
    public static func currentDirectory(ofPid pid: pid_t) -> String? {
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size)
        guard got == size else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : path
    }

    /// Walks *up* from `pid` (exclusive) through at most `maxDepth` parents and returns the first
    /// ancestor that is a known AI CLI (`detectAgent(ofProcess:)`), with that ancestor's pid.
    public static func detectAgent(inAncestorsOf pid: pid_t, maxDepth: Int = 8) -> (agent: AgentKind, pid: pid_t)? {
        guard pid > 0, maxDepth > 0 else { return nil }
        var current = pid
        for _ in 0..<maxDepth {
            guard let parent = parentPid(of: current), parent > 1 else { return nil }
            if let agent = detectAgent(ofProcess: parent) {
                return (agent, parent)
            }
            current = parent
        }
        return nil
    }

    /// Raw `KERN_PROCARGS2` bytes for `pid`: argc, the exec path, argv, then the process's
    /// environment — the only way to read another same-user process's environment on macOS.
    /// Nil when the kernel refuses (a different user's process, or one that has already exited).
    static func procArgs2Buffer(for pid: pid_t) -> [UInt8]? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        let status = buffer.withUnsafeMutableBytes { ptr in
            sysctl(&mib, 3, ptr.baseAddress, &size, nil, 0)
        }
        guard status == 0 else { return nil }
        return Array(buffer.prefix(size))
    }

    /// `pid`'s argv from its `KERN_PROCARGS2` buffer (see `parseProcArgs2` for the layout). Nil when
    /// there is no such process or the kernel refuses.
    public static func arguments(of pid: pid_t) -> [String]? {
        guard let buffer = procArgs2Buffer(for: pid) else { return nil }
        return arguments(inBuffer: buffer)
    }

    static func arguments(inBuffer buffer: [UInt8]) -> [String]? {
        guard buffer.count >= 4 else { return nil }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var offset = 4
        (_, offset) = cString(in: buffer, startingAt: offset)
        while offset < buffer.count, buffer[offset] == 0 { offset += 1 }
        var argv: [String] = []
        while argv.count < Int(argc), offset < buffer.count {
            let (value, next) = cString(in: buffer, startingAt: offset)
            argv.append(value)
            offset = next
        }
        return argv
    }

    /// Reads a single NUL-terminated C string starting at `offset`, returning it and the offset
    /// just past its terminator (or the buffer's end, if the string runs off the end unterminated).
    static func cString(in buffer: [UInt8], startingAt offset: Int) -> (value: String, next: Int) {
        guard offset < buffer.count else { return ("", offset) }
        var end = offset
        while end < buffer.count, buffer[end] != 0 { end += 1 }
        let value = String(decoding: buffer[offset..<end], as: UTF8.self)
        return (value, end < buffer.count ? end + 1 : end)
    }

    /// Parses a raw `KERN_PROCARGS2` buffer into an environment dictionary. Layout: a native-endian
    /// `Int32` argc, then the saved exec path (NUL-terminated), then padding NUL bytes up to the
    /// start of argv[0], then `argc` NUL-terminated argv strings back to back, then the process's
    /// `NAME=VALUE` environment strings, each NUL-terminated, ending at the buffer's end or at the
    /// first empty string.
    static func parseProcArgs2(_ buffer: [UInt8]) -> [String: String] {
        guard buffer.count >= 4 else { return [:] }
        let argc = buffer.withUnsafeBytes { $0.load(as: Int32.self) }
        var offset = 4
        (_, offset) = cString(in: buffer, startingAt: offset) // exec path
        while offset < buffer.count, buffer[offset] == 0 { offset += 1 } // padding before argv[0]
        var remainingArgs = Int(argc)
        while remainingArgs > 0, offset < buffer.count {
            (_, offset) = cString(in: buffer, startingAt: offset)
            remainingArgs -= 1
        }
        var env: [String: String] = [:]
        while offset < buffer.count {
            let (entry, next) = cString(in: buffer, startingAt: offset)
            guard !entry.isEmpty else { break }
            offset = next
            guard let eq = entry.firstIndex(of: "=") else { continue }
            env[String(entry[entry.startIndex..<eq])] = String(entry[entry.index(after: eq)...])
        }
        return env
    }

    /// The value of `name` in `pid`'s environment, read directly from the kernel — for a process
    /// that never inherited it from us. Nil if the kernel refuses or the variable is not set.
    public static func environmentVariable(_ name: String, ofProcess pid: pid_t) -> String? {
        guard let buffer = procArgs2Buffer(for: pid) else { return nil }
        return parseProcArgs2(buffer)[name]
    }

    /// Walks *up* from `pid` (exclusive) through at most `maxDepth` parents and returns the first
    /// non-empty `name` found in an ancestor's real environment (via `KERN_PROCARGS2`), not ours —
    /// an MCP server spawned without the variable in its own `environment` can still recover it
    /// from an ancestor (Codex's or Cursor's CLI process) that did not pass it down.
    public static func environmentVariable(_ name: String, inAncestorsOf pid: pid_t, maxDepth: Int = 8) -> String? {
        environmentVariable(name, inAncestorsOf: pid, maxDepth: maxDepth,
                            parentOf: { parentPid(of: $0) }, variableOf: { environmentVariable($0, ofProcess: $1) })
    }

    /// The walk itself, over any process tree. The kernel hides an Apple binary's environment
    /// from other processes, so tests drive the walk through these two lookups instead.
    static func environmentVariable(
        _ name: String, inAncestorsOf pid: pid_t, maxDepth: Int,
        parentOf: (pid_t) -> pid_t?, variableOf: (String, pid_t) -> String?
    ) -> String? {
        guard pid > 0, maxDepth > 0 else { return nil }
        var current = pid
        for _ in 0..<maxDepth {
            guard let parent = parentOf(current), parent > 1 else { return nil }
            if let value = variableOf(name, parent), !value.isEmpty {
                return value
            }
            current = parent
        }
        return nil
    }

    /// `LINKC_SESSION` from the nearest ancestor that carries one.
    public static func sessionId(inAncestorsOf pid: pid_t, maxDepth: Int = 8) -> String? {
        environmentVariable("LINKC_SESSION", inAncestorsOf: pid, maxDepth: maxDepth)
    }
}
