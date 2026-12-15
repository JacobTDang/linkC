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
        with its exit status (128 + the signal, when a signal ended it). SIGINT, SIGTERM and SIGHUP
        sent to linkc go on to the command, except the Ctrl-C and hangup a terminal sends: those
        reach the command from the terminal itself. While it waits, it says once on stderr which
        run it waits for.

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

        let lock: RepositoryLock
        do {
            lock = try await RepositoryLock.acquire(
                root: root, command: ([command] + commandArguments).joined(separator: " "), environment: environment,
                onWait: { waiting in
                    switch waiting {
                    case .holder(let holder): say("linkc exclusive: waiting for \(holder.pid) (\(holder.command)) in \(root)")
                    case .unrecorded: say("linkc exclusive: waiting for another run in \(root)")
                    }
                })
        } catch {
            say("linkc exclusive: could not take the lock for \(root) — \(error.localizedDescription)")
            return 2
        }
        defer { lock.release() }

        // The command is told it runs inside this hold, so a `linkc exclusive` in it goes ahead.
        let childEnvironment = environment.merging(lock.environment) { _, held in held }
        return await run(executable: executable, argv: [command] + commandArguments, environment: childEnvironment)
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

    /// Starts the command, passes SIGINT, SIGTERM and SIGHUP on to it, and waits for it to end.
    private static func run(executable: String, argv: [String], environment: [String: String]) async -> Int32 {
        // Handlers first: a signal that comes between the lock and the child must not end linkc and leave
        // the command running unlocked. Until the child exists a signal is kept, then passed on.
        let signals = SignalForwarder(for: [SIGINT, SIGTERM, SIGHUP])
        defer { signals.stop() }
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
                        say("linkc exclusive: waiting for \(argv[0]) (pid \(pid)) failed — \(String(cString: strerror(errno)))")
                        continuation.resume(returning: 1)
                        return
                    }
                }
                continuation.resume(returning: exitStatus(of: status))
            }
        }
    }

    /// Whether a signal linkc received goes on to the command. The command shares linkc's process group, so
    /// when that group is its terminal's foreground group, the terminal's own SIGINT (Ctrl-C) and SIGHUP
    /// (hangup) reached the command with linkc's: passing them on again would give it each twice. Anything
    /// else (SIGTERM, which a terminal never sends; a signal sent to linkc's pid while it is in the
    /// background or has no terminal) reached linkc alone.
    static func passesOn(_ signal: Int32, terminalGroup: pid_t?, ownGroup: pid_t) -> Bool {
        guard signal == SIGINT || signal == SIGHUP else { return true }
        return terminalGroup != ownGroup
    }

    /// The foreground process group of this process's controlling terminal, or nil without one. Read from
    /// the terminal itself, not from standard input, which may be a file or a pipe under a terminal.
    fileprivate static func terminalForegroundGroup() -> pid_t? {
        let terminal = open("/dev/tty", O_RDONLY | O_NOCTTY | O_CLOEXEC)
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

    private static func say(_ text: String) {
        FileHandle.standardError.write(Data((text + "\n").utf8))
    }
}

/// Passes signals this process receives on to its child, except the ones its terminal already gave the
/// child (`ExclusiveCommand.passesOn`). A signal that comes before the child exists is kept and passed on
/// when it does.
private final class SignalForwarder: @unchecked Sendable {
    private let numbers: [Int32]
    private let queue = DispatchQueue(label: "com.linkc.exclusive.signals")
    private let state = NSLock()
    private var child: pid_t?
    private var early: [Int32] = []
    private var sources: [DispatchSourceSignal] = []

    init(for numbers: [Int32]) {
        self.numbers = numbers
        for number in numbers {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in self?.received(number) }
            source.resume()
            sources.append(source)
        }
    }

    func forward(to pid: pid_t) {
        let backlog: [Int32] = state.withLock {
            child = pid
            defer { early = [] }
            return early
        }
        for number in backlog { send(number, to: pid) }
    }

    func stop() {
        for source in sources { source.cancel() }
        for number in numbers { signal(number, SIG_DFL) }
    }

    private func received(_ number: Int32) {
        // Judged when it arrives: the terminal's foreground group can change before a kept signal is sent.
        guard ExclusiveCommand.passesOn(number, terminalGroup: ExclusiveCommand.terminalForegroundGroup(), ownGroup: getpgrp()) else { return }
        let target: pid_t? = state.withLock {
            if child == nil { early.append(number) }
            return child
        }
        if let target { send(number, to: target) }
    }

    private func send(_ number: Int32, to pid: pid_t) {
        // A child that has just ended is gone, not a failure.
        if kill(pid, number) != 0, errno != ESRCH {
            NSLog("[linkC exclusive] signal %d to %d failed — %@", number, pid, String(cString: strerror(errno)))
        }
    }
}
