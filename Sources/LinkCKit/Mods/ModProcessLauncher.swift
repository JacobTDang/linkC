import CryptoKit
import Darwin
import Foundation

/// `$.exec` as linkC runs it: `posix_spawn` with an argument array (never a shell), stdin from `/dev/null`, only
/// the environment `environment(from:path:)` keeps, the program leading its own process group so a kill reaches
/// everything it started, each stream read without blocking as it comes and capped, and the group and the
/// program killed at the time limit or when the task is cancelled. Every wait is bounded: a program that will
/// not end, or something it started that keeps its output open, fails the call instead of hanging it.
public struct LiveModProcessLauncher: ModProcessLauncher {
    public init() {}

    /// The variables a program inherits from linkC; every `LC_` one too. Nothing else of linkC's environment
    /// (tokens, keys, the agent socket, `DYLD_` settings) reaches it.
    static let inheritedVariables: Set<String> = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG"]

    /// The environment a program runs with: the allowed variables of `inherited`, `path` as its `PATH` when
    /// given, and `TERM=dumb`.
    static func environment(from inherited: [String: String], path: String?) -> [String: String] {
        var kept = inherited.filter { inheritedVariables.contains($0.key) || $0.key.hasPrefix("LC_") }
        if let path { kept["PATH"] = path }
        kept["TERM"] = "dumb"
        return kept
    }

    public func run(_ executable: String, arguments: [String], in folder: URL, path: String?, limits: ModConnectorLimits) async throws -> ModExecResult {
        let control = Control()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    do {
                        continuation.resume(returning: try Self.runBlocking(
                            executable, arguments: arguments, in: folder, path: path, limits: limits, control: control))
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            control.kill(because: ModFailure(message: "cancelled: the mod stopped, so \(executable) was killed"))
        }
    }

    /// The running program, and why linkC killed it, when it did. Read and set from several threads.
    private final class Control: @unchecked Sendable {
        private let lock = NSLock()
        private var leader: pid_t?
        /// Set once the leader has exited: its pid may be reused after it is reaped, so it is signalled no more.
        private var leaderExited = false
        private var reason: ModFailure?

        /// Notes the program. False when it was to be killed before it started: it is killed now.
        func started(_ pid: pid_t) -> Bool {
            lock.withLock {
                leader = pid
                guard reason != nil else { return true }
                signal(SIGKILL)
                return false
            }
        }

        /// Kills the group and the leader at once; the first reason given is the one said.
        func kill(because failure: ModFailure) {
            lock.withLock {
                if reason == nil { reason = failure }
                signal(SIGKILL)
            }
        }

        /// Kills the group again: something the program started may hold its output after it exited.
        func killGroup() { lock.withLock { signal(SIGKILL) } }

        func exited() { lock.withLock { leaderExited = true } }

        var why: ModFailure? { lock.withLock { reason } }

        /// Under the lock. The group, and the leader by its pid too, in case it did not lead a group of its own.
        private func signal(_ signal: Int32) {
            guard let leader else { return }
            Darwin.kill(-leader, signal)
            if !leaderExited { Darwin.kill(leader, signal) }
        }
    }

    /// Reads one stream to its end with non-blocking reads, keeping at most `limit` bytes. Past the limit it
    /// says so once and reads on, so the program is never left blocked on a full pipe. It stops at the end of
    /// the stream, on a read error, or when told to, and then closes its descriptor.
    private final class Drain: @unchecked Sendable {
        private let lock = NSLock()
        private var kept = Data()
        private var stopping = false
        private var failure: String?
        private let finished = DispatchSemaphore(value: 0)
        private let fd: Int32

        init(_ fd: Int32) { self.fd = fd }

        var data: Data { lock.withLock { kept } }
        /// Why reading failed, when it did.
        var error: String? { lock.withLock { failure } }

        func start(limit: Int, over: @escaping @Sendable () -> Void) {
            Thread.detachNewThread { [self] in
                var overflowed = false
                var buffer = [UInt8](repeating: 0, count: 64 * 1024)
                while !lock.withLock({ stopping }) {
                    var ready = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let polled = poll(&ready, 1, 50)
                    if polled == 0 { continue }
                    if polled < 0 {
                        if errno == EINTR { continue }
                        lock.withLock { failure = String(cString: strerror(errno)) }
                        break
                    }
                    let count = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
                    if count == 0 { break }
                    if count < 0 {
                        if errno == EAGAIN || errno == EINTR { continue }
                        lock.withLock { failure = String(cString: strerror(errno)) }
                        break
                    }
                    let tooMuch: Bool = lock.withLock {
                        let room = limit - kept.count
                        if room > 0 { kept.append(contentsOf: buffer[0..<min(count, room)]) }
                        return count > room
                    }
                    if tooMuch, !overflowed {
                        overflowed = true
                        over()
                    }
                }
                close(fd)
                finished.signal()
            }
        }

        /// Whether the stream ended within `seconds`. A drain that ended stays ended.
        func ended(within seconds: TimeInterval) -> Bool {
            guard finished.wait(timeout: .now() + seconds) == .success else { return false }
            finished.signal()
            return true
        }

        /// Stops reading: the thread ends within one poll and closes the descriptor.
        func stop() { lock.withLock { stopping = true } }
    }

    /// A pipe whose read end does not block and is not inherited: linkC reads it, the program writes the other.
    private static func makePipe(_ name: String) throws -> (read: Int32, write: Int32) {
        var ends: [Int32] = [0, 0]
        guard pipe(&ends) == 0 else { throw ModFailure(message: "\(name) could not start: no pipe: \(String(cString: strerror(errno)))") }
        guard fcntl(ends[0], F_SETFL, fcntl(ends[0], F_GETFL) | O_NONBLOCK) == 0,
              fcntl(ends[0], F_SETFD, FD_CLOEXEC) == 0, fcntl(ends[1], F_SETFD, FD_CLOEXEC) == 0 else {
            let error = String(cString: strerror(errno))
            close(ends[0])
            close(ends[1])
            throw ModFailure(message: "\(name) could not start: its pipe could not be set up: \(error)")
        }
        return (ends[0], ends[1])
    }

    private static func runBlocking(
        _ executable: String, arguments: [String], in folder: URL, path: String?, limits: ModConnectorLimits, control: Control
    ) throws -> ModExecResult {
        let name = (executable as NSString).lastPathComponent
        let grace = limits.execGrace
        let stdout = try makePipe(name)
        let stderr: (read: Int32, write: Int32)
        do { stderr = try makePipe(name) } catch {
            close(stdout.read)
            close(stdout.write)
            throw error
        }
        let leader: pid_t
        do {
            leader = try LiveProcessRunner.spawnGroupLeader(
                executable: executable, args: arguments, cwd: folder,
                environment: environment(from: ProcessInfo.processInfo.environment, path: path), inheritsEnvironment: false,
                stdout: stdout.write, stderr: stderr.write, inheritsStdin: false)
        } catch {
            for fd in [stdout.read, stdout.write, stderr.read, stderr.write] { close(fd) }
            throw ModFailure(message: "\(name) could not start: \((error as? LinkCError)?.errorDescription ?? "\(error)")")
        }
        // The child has its own copies of the write ends: the reads end only once these are closed too.
        close(stdout.write)
        close(stderr.write)
        let out = Drain(stdout.read)
        let err = Drain(stderr.read)
        let drains = [out, err]

        let exited = DispatchSemaphore(value: 0)
        let status = Status()
        Thread.detachNewThread {
            status.set(reap(leader, exited: control.exited))
            exited.signal()
        }
        guard control.started(leader) else {
            // Killed before it started: nothing was read, and the reads stop at once.
            drains.forEach { $0.start(limit: 0) {} }
            drains.forEach { $0.stop() }
            _ = exited.wait(timeout: .now() + grace)
            throw control.why ?? ModFailure(message: "\(name) was killed before it started")
        }

        let limit = limits.execOutputLimit
        let size = limit % 1_048_576 == 0 ? "\(limit / 1_048_576) MB" : "\(limit) bytes"
        out.start(limit: limit) {
            control.kill(because: ModFailure(message: "\(name) wrote more than \(size) to stdout, so it was killed"))
        }
        err.start(limit: limit) {
            control.kill(because: ModFailure(message: "\(name) wrote more than \(size) to stderr, so it was killed"))
        }

        if exited.wait(timeout: .now() + limits.execTimeout) == .timedOut {
            control.kill(because: ModFailure(message: "\(name) ran longer than \(limits.execTimeout.formatted()) s, so it was killed"))
            guard exited.wait(timeout: .now() + grace) == .success else {
                drains.forEach { $0.stop() }
                throw ModFailure(message: "\(name) was killed but did not end within \(grace.formatted()) s")
            }
        }
        // What the program started may still hold its pipes after it exits: the group goes too, then. Something
        // that left the group cannot be reached: the call fails instead of waiting for it.
        if !drains.allSatisfy({ $0.ended(within: grace) }) {
            control.killGroup()
            if !drains.allSatisfy({ $0.ended(within: grace) }) {
                drains.forEach { $0.stop() }
                throw ModFailure(message: "\(name) exited, but something it started kept its output open")
            }
        }
        if let why = control.why { throw why }
        for (stream, drain) in [("stdout", out), ("stderr", err)] {
            if let error = drain.error { throw ModFailure(message: "reading the \(stream) of \(name) failed: \(error)") }
        }
        let (raw, waitError) = status.value
        guard waitError == 0 else {
            throw ModFailure(message: "waiting for \(name) failed: \(String(cString: strerror(waitError)))")
        }
        let signal = raw & 0o177
        guard signal == 0 else { throw ModFailure(message: "\(name) was ended by signal \(signal)") }
        return ModExecResult(code: (raw >> 8) & 0xff, stdout: out.data, stderr: err.data)
    }

    private final class Status: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: (Int32, Int32) = (0, 0)
        var value: (Int32, Int32) { lock.withLock { stored } }
        func set(_ value: (Int32, Int32)) { lock.withLock { stored = value } }
    }

    /// Waits for `pid` to exit: its raw wait status, or the errno of a failed wait. `exited` runs once it has
    /// exited and before it is reaped, while its pid still names it.
    private static func reap(_ pid: pid_t, exited: () -> Void) -> (Int32, Int32) {
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 {
            let error = errno
            if error != EINTR {
                exited()
                return (0, error)
            }
        }
        exited()
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1 {
            let error = errno
            if error != EINTR { return (0, error) }
        }
        return (status, 0)
    }
}

/// The `PATH` of the user's login shell, read once by asking it: where a bare `exec` command is found.
enum LoginShellPath {
    /// Put before the value, so what the shell's startup files print first is left out.
    static let marker = "__LINKC_LOGIN_PATH__="

    @Sendable static func read() async throws -> String {
        let shell = ShellResolver.loginShell()
        let result: ProcessResult
        do {
            result = try await LiveProcessRunner().runCapturing(
                shell, args: ["-l", "-c", "printf '%s%s' '\(marker)' \"$PATH\""],
                cwd: FileManager.default.homeDirectoryForCurrentUser, timeout: 15)
        } catch {
            throw ModFailure(message: "the login shell \(shell) could not be asked for its PATH: \(error)")
        }
        guard result.status == 0 else {
            throw ModFailure(message: "the login shell \(shell) exited with status \(result.status) when asked for its PATH")
        }
        return try parse(result.stdout, shell: shell)
    }

    static func parse(_ output: String, shell: String) throws -> String {
        guard let range = output.range(of: marker, options: .backwards) else {
            throw ModFailure(message: "the login shell \(shell) did not say its PATH")
        }
        let path = String(output[range.upperBound...]).trimmingCharacters(in: .newlines)
        guard !path.isEmpty else { throw ModFailure(message: "the login shell \(shell) has an empty PATH") }
        return path
    }
}

/// Where each `exec` command of a mod is: an absolute path as written, a bare name at the first folder of the
/// login shell's `PATH` that holds a program by that name. Found once, as the mod loads, and pinned with the
/// SHA-256 of its bytes: the trust prompt shows the paths, the trust answer is about those programs, and only
/// they run.
enum ModCommandResolver {
    /// Whether `path` names a regular file (links followed) the user may execute.
    static func isProgram(_ path: String) -> Bool {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return false }
        return access(path, X_OK) == 0
    }

    /// Each found program with the SHA-256 of its bytes. A program that cannot be read fails the mod: it is
    /// not run unseen.
    static func pin(_ found: [String: String]) throws -> [String: ModPinnedProgram] {
        var pinned: [String: ModPinnedProgram] = [:]
        for (command, path) in found {
            do {
                pinned[command] = ModPinnedProgram(path: path, digest: try digest(of: path))
            } catch {
                throw ModFailure(
                    message: #"exec command "\#(command)" at \#(path) could not be read: \#(error.localizedDescription)"#, file: ModManifest.fileName)
            }
        }
        return pinned
    }

    /// The SHA-256 of the file at `path`, read in pieces, as lowercase hex.
    static func digest(of path: String) throws -> String {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// `commands` by name, each with the absolute path it runs, found on `loginPath`.
    static func resolve(_ commands: [String], path loginPath: String, isProgram: (String) -> Bool = isProgram) throws -> [String: String] {
        var found: [String: String] = [:]
        // Only absolute folders: an empty or relative entry would find the program wherever it runs from.
        let folders = loginPath.split(separator: ":").map(String.init).filter { $0.hasPrefix("/") }
        for command in commands {
            if command.hasPrefix("/") {
                guard isProgram(command) else {
                    throw ModFailure(message: #"exec command "\#(command)" is not a program this user may run"#, file: ModManifest.fileName)
                }
                found[command] = command
                continue
            }
            guard let folder = folders.first(where: { isProgram(($0 as NSString).appendingPathComponent(command)) }) else {
                throw ModFailure(message: #"exec command "\#(command)" is not on your login shell's PATH"#, file: ModManifest.fileName)
            }
            found[command] = (folder as NSString).appendingPathComponent(command)
        }
        return found
    }
}
