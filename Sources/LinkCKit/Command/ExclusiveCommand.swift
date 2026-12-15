import Darwin
import Foundation

/// `linkc exclusive [--] <command> [args ...]`: runs a command once nothing else holds the repository's
/// lock (`RepositoryLock`), so two heavy runs in two worktrees of one repository never overlap. Parsing,
/// the lock and the child are here; the executable only calls `main`.
public enum ExclusiveCommand {
    public static let usage = """
        Usage: linkc exclusive [--] <command> [args ...]

        Runs <command> once no other `linkc exclusive` run, and no linkC verification, holds this
        repository: the one the current folder is in, every worktree of it included. Use it for a
        full test suite or any other command that must not run twice at once in one repository.

        The command runs without a shell, with this terminal's input and output, and linkc exits
        with its exit status (128 + the signal, when a signal ended it). SIGINT, SIGQUIT, SIGTERM
        and SIGHUP sent to linkc go on to the command, except what the terminal has given it
        already. A terminal's Ctrl-C and Ctrl-\\ go to its whole foreground group, which holds the
        command too: linkc does not send one on when the command was sent a signal at that
        moment. The hangup after the end of the session's leader (the shell) goes to the group
        as well, and is not sent on either; one sent to linkc when it is the leader (ssh -t, a
        tmux window) is. A signal that comes before the command has started stops it from
        starting: linkc exits with 128 + the signal. While it waits, it says once on stderr
        which run it waits for.

        A `linkc exclusive` that the command itself runs (a script that calls it) goes ahead: the
        command is given a token for the repository in its environment. A command started with a
        scrubbed environment (env -i) has no token, and waits for the run it is part of.

        Exit status 2: a usage error, not in a git repository, or the lock could not be taken.
        Exit status 127: the command could not be started.
          --        the rest is the command, even words that start with -
          -h, --help
                    show this help
        """

    public enum Parsed: Equatable, Sendable {
        case help
        case run(command: String, arguments: [String])
    }

    public struct UsageError: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    public static func parse(_ arguments: [String]) throws -> Parsed {
        var rest = arguments[...]
        if rest.first == "--help" || rest.first == "-h" { return .help }
        if rest.first == "--" {
            rest = rest.dropFirst()
        } else if let first = rest.first, first.hasPrefix("-") {
            throw UsageError(description: "unknown option \(first); put -- before a command that starts with a dash")
        }
        guard let command = rest.first, !command.isEmpty else {
            throw UsageError(description: "needs a command to run")
        }
        return .run(command: command, arguments: Array(rest.dropFirst()))
    }

    /// Runs the command and returns the status `linkc` exits with. `arguments` are the ones after `exclusive`.
    public static func main(arguments: [String]) async -> Int32 {
        let parsed: Parsed
        do {
            parsed = try parse(arguments)
        } catch {
            say("linkc exclusive: \(error)\n\n\(usage)")
            return 2
        }
        guard case .run(let command, let commandArguments) = parsed else {
            print(usage)
            return 0
        }
        let environment = ProcessInfo.processInfo.environment
        let folder = FileManager.default.currentDirectoryPath

        // A command that cannot start is found before the wait, not after it.
        let executable: String
        switch resolve(command, in: folder, searching: environment["PATH"]) {
        case .success(let found): executable = found
        case .failure(let failure):
            say("linkc exclusive: \(failure)")
            return 127
        }
        // Only linkC's own app: the CLI itself may run, a script nests it.
        if let refusal = SelfLaunch.refusal(executable: executable, ownExecutable: nil) {
            say("linkc exclusive: not running \(executable): \(refusal)")
            return 127
        }

        guard GitClient.isRepository(URL(fileURLWithPath: folder)) else {
            say("linkc exclusive: \(folder) is not in a git repository")
            return 2
        }
        let root: String
        do {
            root = try await SharedBrowser.repositoryRoot(of: folder, runner: LiveProcessRunner(), git: GitClient.resolveGit())
        } catch {
            say("linkc exclusive: could not find the repository of \(folder) — \(error.localizedDescription)")
            return 2
        }

        // From here to the command's start, a signal stops the run instead of ending linkc where it stands:
        // one that comes between the lock and the child must not leave the command running unlocked or
        // start it anyway, and one that comes during the wait ends the wait.
        let signals = SignalForwarder(for: [SIGINT, SIGQUIT, SIGTERM, SIGHUP])
        defer { signals.stop() }
        let acquiring = Task {
            try await RepositoryLock.acquire(
                root: root, command: ([command] + commandArguments).joined(separator: " "), environment: environment,
                onWait: { waiting in
                    switch waiting {
                    case .holder(let holder): say("linkc exclusive: waiting for \(holder.pid) (\(holder.command)) in \(root)")
                    case .unrecorded: say("linkc exclusive: waiting for another run in \(root)")
                    }
                })
        }
        signals.onStopRequest { acquiring.cancel() }
        let lock: RepositoryLock
        do {
            lock = try await acquiring.value
        } catch {
            if let number = signals.stopRequest {
                say("linkc exclusive: stopped by \(Self.name(of: number)) while waiting for the lock; the command did not start")
                return 128 + number
            }
            say("linkc exclusive: could not take the lock for \(root) — \(error.localizedDescription)")
            return 2
        }
        defer { lock.release() }

        // The command is told it runs inside this hold, so a `linkc exclusive` in it goes ahead.
        let childEnvironment = environment.merging(lock.environment) { _, held in held }
        return await run(executable: executable, argv: [command] + commandArguments, environment: childEnvironment, signals: signals)
    }

    // MARK: - Finding the command

    /// The file `command` names: itself when it has a slash in it (from `folder` when relative), else the
    /// first executable of that name on `path`. What a shell would run, without the shell.
    static func resolve(_ command: String, in folder: String, searching path: String?) -> Result<String, ResolveFailure> {
        func isProgram(_ candidate: String) -> Bool {
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: candidate, isDirectory: &isDirectory)
                && !isDirectory.boolValue && FileManager.default.isExecutableFile(atPath: candidate)
        }
        if command.contains("/") {
            let candidate = command.hasPrefix("/") ? command : "\(folder)/\(command)"
            return isProgram(candidate) ? .success(candidate) : .failure(ResolveFailure(description: "\(command): no such file, or it is not executable"))
        }
        // Where `execvp` looks when PATH is unset.
        for entry in (path ?? "/usr/bin:/bin").split(separator: ":", omittingEmptySubsequences: false) {
            let directory = entry.isEmpty ? folder : String(entry)
            let candidate = "\(directory)/\(command)"
            if isProgram(candidate) { return .success(candidate) }
        }
        return .failure(ResolveFailure(description: "\(command): command not found"))
    }

    struct ResolveFailure: Error, CustomStringConvertible {
        let description: String
    }

    // MARK: - Running it

    /// Starts the command unless a signal has come first, passes signals on to it as `SignalForwarder` does,
    /// and waits for it to end.
    private static func run(executable: String, argv: [String], environment: [String: String], signals: SignalForwarder) async -> Int32 {
        if let number = signals.beginSpawn() {
            say("linkc exclusive: stopped by \(name(of: number)) before the command started; it did not start")
            return 128 + number
        }
        let pid: pid_t
        do {
            pid = try spawn(executable: executable, argv: argv, environment: environment)
        } catch {
            say("linkc exclusive: \(error)")
            return 127
        }
        signals.forward(to: pid)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                var status: Int32 = 0
                while waitpid(pid, &status, 0) == -1 {
                    guard errno == EINTR else {
                        signals.commandEnded()
                        say("linkc exclusive: waiting for \(argv[0]) (pid \(pid)) failed — \(String(cString: strerror(errno)))")
                        continuation.resume(returning: 1)
                        return
                    }
                }
                // Reaped: its pid is free to be given to another process, so nothing is sent to it from here.
                signals.commandEnded()
                continuation.resume(returning: exitStatus(of: status))
            }
        }
    }

    static func name(of signal: Int32) -> String {
        switch signal {
        case SIGINT: return "SIGINT"
        case SIGQUIT: return "SIGQUIT"
        case SIGTERM: return "SIGTERM"
        case SIGHUP: return "SIGHUP"
        default: return "signal \(signal)"
        }
    }

    /// The foreground process group of this process's controlling terminal, or nil without one. Read from
    /// the terminal itself, not from standard input, which may be a file or a pipe under a terminal. Opened
    /// without waiting: a terminal that has hung up never finishes an open that waits for it.
    fileprivate static func terminalForegroundGroup() -> pid_t? {
        let terminal = open("/dev/tty", O_RDONLY | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard terminal >= 0 else {
            // ENXIO: no controlling terminal, which is an answer. Anything else is not.
            if errno != ENXIO { NSLog("[linkC exclusive] /dev/tty cannot be opened — %@", String(cString: strerror(errno))) }
            return nil
        }
        defer { close(terminal) }
        let group = tcgetpgrp(terminal)
        return group > 0 ? group : nil
    }

    /// What a shell reports for a finished command: its exit code, or 128 + the signal that ended it.
    static func exitStatus(of waitStatus: Int32) -> Int32 {
        let signal = waitStatus & 0o177
        return signal == 0 ? (waitStatus >> 8) & 0xff : 128 + signal
    }

    /// The child shares this process's group, so a terminal's Ctrl-C reaches it and it can still read the
    /// terminal. Only the three standard descriptors go to it: the lock stays with this process.
    private static func spawn(executable: String, argv: [String], environment: [String: String]) throws -> pid_t {
        func require(_ result: Int32, _ call: String) throws {
            guard result == 0 else { throw LinkCError.process("\(call) failed for \(executable): \(String(cString: strerror(result)))") }
        }
        var actions: posix_spawn_file_actions_t?
        try require(posix_spawn_file_actions_init(&actions), "posix_spawn_file_actions_init")
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attributes: posix_spawnattr_t?
        try require(posix_spawnattr_init(&attributes), "posix_spawnattr_init")
        defer { posix_spawnattr_destroy(&attributes) }

        for descriptor in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] {
            try require(posix_spawn_file_actions_addinherit_np(&actions, descriptor), "posix_spawn_file_actions_addinherit_np")
        }
        // Signals ignored here to be forwarded are ignored by nobody in the child.
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        try require(posix_spawnattr_setsigmask(&attributes, &noSignals), "posix_spawnattr_setsigmask")
        try require(posix_spawnattr_setsigdefault(&attributes, &allSignals), "posix_spawnattr_setsigdefault")
        let flags = POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_CLOEXEC_DEFAULT
        try require(posix_spawnattr_setflags(&attributes, Int16(flags)), "posix_spawnattr_setflags")

        let arguments = argv.map { strdup($0) } + [nil]
        defer { arguments.forEach { free($0) } }
        let variables = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { variables.forEach { free($0) } }
        var pid: pid_t = 0
        let started = posix_spawn(&pid, executable, &actions, &attributes, arguments, variables)
        guard started == 0 else {
            throw LinkCError.process("could not start \(executable): \(String(cString: strerror(started)))")
        }
        return pid
    }

    /// A line on stderr. A hangup leaves stderr dead, and a line that cannot be written then has nowhere
    /// to go: it is dropped, and what the line was about (the exit status) still stands.
    private static func say(_ text: String) {
        try? FileHandle.standardError.write(contentsOf: Data((text + "\n").utf8))
    }
}

/// What `ExclusiveCommand` does with each signal it catches, step by step, with no signals or processes in
/// it. Before the command exists a signal stops the run; after, it goes on to the command unless the
/// command has had it already.
struct SignalCourse {
    /// A signal linkc caught, and the process the kernel names as its sender (`si_pid`). On macOS that is the
    /// process that caused it, a terminal's signal included: the one that wrote Ctrl-C to the terminal, or
    /// the session leader that ended. It is no sign of a terminal's signal or a `kill`'s, only of who.
    struct Note: Equatable, Sendable {
        var number: Int32
        var sender: pid_t
    }

    /// What is known when a signal is judged.
    struct Context: Equatable {
        /// linkc's process group is the foreground group of its terminal.
        var foreground: Bool
        /// The session's leader, and whether linkc itself is.
        var sessionLeader: pid_t
        var leadsSession: Bool
        /// The command was itself sent a signal at that moment (`CommandSignals`).
        var commandWasSignalled: Bool
    }

    enum Phase: Equatable {
        /// The command has not been started.
        case beforeStart
        /// Starting it: it may or may not exist yet.
        case starting
        case running(pid_t)
        /// It has ended and been reaped: its pid may be anyone's.
        case ended
    }

    enum Action: Equatable {
        case nothing
        /// The first signal before the command started: the run stops, and the wait for the lock ends.
        case stopTheRun
        /// The command is running and may be sent this signal (`passesOn` says whether it is).
        case consider(Note, pid_t)
    }

    private(set) var phase = Phase.beforeStart
    /// The signal that stopped the run, if one did.
    private(set) var stopRequest: Int32?
    private var kept: [Note] = []

    /// Whether a signal linkc caught goes on to the command. The command shares linkc's process group, so
    /// what the terminal sends its foreground group reaches both, and sending it on would give the command two:
    /// - Ctrl-C and Ctrl-backslash go to the foreground group. A `kill` of linkc alone does not, and looks the
    ///   same from here (the kernel gives the same sender and code), so the command is asked: it was sent a
    ///   signal at that moment, or it was not.
    /// - A hangup goes to the session's leader, and to the foreground group when the leader ends: so it
    ///   comes to linkc from the leader, and the command has it. When linkc leads, the hangup is its alone.
    /// - SIGTERM is no terminal's.
    static func passesOn(_ note: Note, _ context: Context) -> Bool {
        switch note.number {
        case SIGINT, SIGQUIT: return !(context.foreground && context.commandWasSignalled)
        case SIGHUP: return context.leadsSession || note.sender != context.sessionLeader
        default: return true
        }
    }

    mutating func received(_ note: Note) -> Action {
        switch phase {
        case .beforeStart:
            // Nothing to pass it on to, whoever sent it: the command is not to start.
            guard stopRequest == nil else { return .nothing }
            stopRequest = note.number
            return .stopTheRun
        case .starting:
            // The command may or may not exist yet: kept, and judged once it does.
            kept.append(note)
            return .nothing
        case .running(let pid):
            return .consider(note, pid)
        case .ended:
            return .nothing
        }
    }

    /// The signal that came before the start, which means the command does not start; otherwise the course
    /// goes on to the start.
    mutating func beginStart() -> Int32? {
        if let stopRequest { return stopRequest }
        phase = .starting
        return nil
    }

    /// The command exists: the signals kept while it started are to be judged now.
    mutating func started(pid: pid_t) -> [Note] {
        phase = .running(pid)
        defer { kept = [] }
        return kept
    }

    mutating func ended() { phase = .ended }

    func isRunning(_ pid: pid_t) -> Bool { phase == .running(pid) }
}

/// When the command was itself sent a signal, as a clock reads it (nanoseconds), so that a signal linkc
/// caught can be told from one the terminal gave both. The kernel tells a signal's receiver nothing about
/// whether it came from the terminal or from a `kill`, but it does tell a watcher of the command that the
/// command was signalled, and a terminal's signal is signalled to linkc and the command in the same instant.
/// It does not say which signal: a command's children ending signal it too (SIGCHLD), so this is asked of a
/// signal only when a terminal could have sent it.
struct CommandSignals {
    /// How far apart linkc's signal and the command's may be to be the same one.
    static let window: UInt64 = 25_000_000
    /// What a signal linkc itself sends the command is not another's: events this soon after one are its own.
    static let ownSendQuiet: UInt64 = 5_000_000
    private var signalled: [UInt64] = []
    private var sent: [UInt64] = []

    mutating func commandWasSignalled(at time: UInt64) {
        if sent.contains(where: { time >= $0 && time - $0 <= Self.ownSendQuiet }) { return }
        signalled.append(time)
        if signalled.count > 64 { signalled.removeFirst(signalled.count - 64) }
    }

    mutating func linkcSent(at time: UInt64) {
        sent.append(time)
        if sent.count > 64 { sent.removeFirst(sent.count - 64) }
    }

    func commandWasSignalled(near time: UInt64) -> Bool {
        signalled.contains { ($0 > time ? $0 - time : time - $0) <= Self.window }
    }
}

/// Catches the signals linkc is to pass on and applies `SignalCourse` to them. A handler may only do what is
/// safe in one, so it writes the signal and its sender to a pipe and the course is applied by a reader on a
/// queue of its own. A signal that goes to a running command waits a moment for the command's own signals to
/// be seen (`CommandSignals`), then goes on unless the command had it already.
final class SignalForwarder: @unchecked Sendable {
    /// How long a signal waits for the command's own to be seen: the kernel signals the group in one go, and
    /// the watcher is told within a millisecond or so of that.
    static let grace: DispatchTimeInterval = .milliseconds(25)

    private let numbers: [Int32]
    private let queue = DispatchQueue(label: "com.linkc.exclusive.signals")
    private let state = NSLock()
    private var course = SignalCourse()
    private var stopHandler: (@Sendable () -> Void)?
    private let reading: Int32
    private let writing: Int32
    private var source: DispatchSourceRead?
    private let sessionLeader = getsid(0)
    private let leadsSession = getsid(0) == getpid()
    // Used on `queue` only.
    private var commandSignals = CommandSignals()
    private var watcher: DispatchSourceProcess?

    init(for numbers: [Int32]) {
        self.numbers = numbers
        var ends: [Int32] = [0, 0]
        precondition(pipe(&ends) == 0, "pipe failed: \(String(cString: strerror(errno)))")
        reading = ends[0]
        writing = ends[1]
        for end in ends {
            // Not inherited by the command, and never blocking: a handler must not wait for a reader.
            _ = fcntl(end, F_SETFD, FD_CLOEXEC)
            _ = fcntl(end, F_SETFL, fcntl(end, F_GETFL) | O_NONBLOCK)
        }
        signalReports = writing

        let reader = DispatchSource.makeReadSource(fileDescriptor: reading, queue: queue)
        reader.setEventHandler { [weak self] in self?.drain() }
        let readingEnd = reading
        reader.setCancelHandler { close(readingEnd) }
        reader.resume()
        source = reader

        for number in numbers {
            var action = sigaction()
            action.__sigaction_u.__sa_sigaction = { number, info, _ in
                var note = SignalCourse.Note(number: number, sender: info?.pointee.si_pid ?? 0)
                // A full pipe drops the report: there is nothing else to do in a handler.
                withUnsafeBytes(of: &note) { _ = write(signalReports, $0.baseAddress, $0.count) }
            }
            action.sa_flags = SA_SIGINFO | SA_RESTART
            sigemptyset(&action.sa_mask)
            sigaction(number, &action, nil)
        }
    }

    /// Calls `handler` when a signal stops the run (at once, if one already has).
    func onStopRequest(_ handler: @escaping @Sendable () -> Void) {
        let already: Bool = state.withLock {
            stopHandler = handler
            return course.stopRequest != nil
        }
        if already { handler() }
    }

    var stopRequest: Int32? { state.withLock { course.stopRequest } }

    /// The signal that stopped the run, or nil when the command may start.
    func beginSpawn() -> Int32? { state.withLock { course.beginStart() } }

    func forward(to pid: pid_t) {
        // Watched before it is judged what has come: from here its own signals are seen.
        let watching = DispatchSource.makeProcessSource(identifier: pid, eventMask: .signal, queue: queue)
        watching.setEventHandler { [weak self] in self?.commandSignals.commandWasSignalled(at: DispatchTime.now().uptimeNanoseconds) }
        queue.sync { watcher = watching }
        watching.resume()
        let backlog = state.withLock { course.started(pid: pid) }
        for note in backlog { consider(note, pid) }
    }

    func commandEnded() { state.withLock { course.ended() } }

    func stop() {
        for number in numbers { signal(number, SIG_DFL) }
        source?.cancel()
        source = nil
        queue.sync {
            watcher?.cancel()
            watcher = nil
        }
        signalReports = -1
        close(writing)
    }

    private func drain() {
        var note = SignalCourse.Note(number: 0, sender: 0)
        while read(reading, &note, MemoryLayout<SignalCourse.Note>.size) == MemoryLayout<SignalCourse.Note>.size {
            let (action, handler) = state.withLock { (course.received(note), stopHandler) }
            switch action {
            case .nothing: break
            case .stopTheRun: handler?()
            case .consider(let note, let pid): consider(note, pid)
            }
        }
    }

    private func consider(_ note: SignalCourse.Note, _ pid: pid_t) {
        let caught = DispatchTime.now().uptimeNanoseconds
        // Judged as it arrives: the terminal's foreground group can change before it is sent. Only a Ctrl-C
        // and its like depend on it, and a hung-up terminal has nothing to say.
        let foreground = note.number == SIGINT || note.number == SIGQUIT ? ExclusiveCommand.terminalForegroundGroup() == getpgrp() : false
        queue.asyncAfter(deadline: .now() + Self.grace) { [self] in
            let context = SignalCourse.Context(foreground: foreground, sessionLeader: sessionLeader, leadsSession: leadsSession,
                                               commandWasSignalled: commandSignals.commandWasSignalled(near: caught))
            guard SignalCourse.passesOn(note, context) else { return }
            guard state.withLock({ course.isRunning(pid) }) else { return }
            commandSignals.linkcSent(at: DispatchTime.now().uptimeNanoseconds)
            // A command that has just ended is gone, not a failure.
            if kill(pid, note.number) != 0, errno != ESRCH {
                NSLog("[linkC exclusive] signal %d to %d failed — %@", note.number, pid, String(cString: strerror(errno)))
            }
        }
    }
}

/// Where a signal handler reports: the write end of the forwarder's pipe, set before any handler is installed.
nonisolated(unsafe) private var signalReports: Int32 = -1
