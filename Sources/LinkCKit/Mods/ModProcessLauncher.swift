import CryptoKit
import Darwin
import Foundation

/// `$.exec` as linkC runs it: `posix_spawn` with an argument array (never a shell), stdin from `/dev/null`, the
/// program leading its own process group so a kill reaches everything it started, each stream read as it
/// comes and capped, and the group killed at the time limit or when the task is cancelled.
public struct LiveModProcessLauncher: ModProcessLauncher {
    public init() {}

    public func run(_ executable: String, arguments: [String], in folder: URL, path: String?, limits: ModConnectorLimits) async throws -> ModExecResult {
        let control = Control()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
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

    /// The running program's group, and why linkC killed it, when it did. Read and set from several threads.
    private final class Control: @unchecked Sendable {
        private let lock = NSLock()
        private var group: pid_t?
        private var reason: ModFailure?

        /// Notes the group. False when it was to be killed before it started: it is killed now.
        func started(_ group: pid_t) -> Bool {
            let killNow: Bool = lock.withLock {
                self.group = group
                return reason != nil
            }
            if killNow { Darwin.kill(-group, SIGKILL) }
            return !killNow
        }

        /// Kills the group at once; the first reason given is the one said.
        func kill(because failure: ModFailure) {
            let group: pid_t? = lock.withLock {
                if reason == nil { reason = failure }
                return self.group
            }
            if let group { Darwin.kill(-group, SIGKILL) }
        }

        var why: ModFailure? { lock.withLock { reason } }
    }

    /// Reads one stream to its end, keeping at most `limit` bytes. Past the limit it kills the group and
    /// reads on, so the program is never left blocked on a full pipe.
    private final class Drain: @unchecked Sendable {
        private let lock = NSLock()
        private var kept = Data()
        let done = DispatchSemaphore(value: 0)

        var data: Data { lock.withLock { kept } }

        func read(_ handle: FileHandle, limit: Int, over: @escaping @Sendable () -> Void) {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var overflowed = false
                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }
                    let tooMuch: Bool = lock.withLock {
                        let room = limit - kept.count
                        if room > 0 { kept.append(chunk.prefix(room)) }
                        return chunk.count > room
                    }
                    if tooMuch, !overflowed {
                        overflowed = true
                        over()
                    }
                }
                done.signal()
            }
        }
    }

    private static func runBlocking(
        _ executable: String, arguments: [String], in folder: URL, path: String?, limits: ModConnectorLimits, control: Control
    ) throws -> ModExecResult {
        let name = (executable as NSString).lastPathComponent
        let stdout = Pipe()
        let stderr = Pipe()
        let group: pid_t
        do {
            group = try LiveProcessRunner.spawnGroupLeader(
                executable: executable, args: arguments, cwd: folder, environment: path.map { ["PATH": $0] },
                stdout: stdout.fileHandleForWriting.fileDescriptor, stderr: stderr.fileHandleForWriting.fileDescriptor,
                inheritsStdin: false)
        } catch {
            throw ModFailure(message: "\(name) could not start: \((error as? LinkCError)?.errorDescription ?? "\(error)")")
        }
        // The child has its own copies of the write ends: the reads end only once these are closed too.
        try? stdout.fileHandleForWriting.close()
        try? stderr.fileHandleForWriting.close()
        guard control.started(group) else {
            _ = reap(group)
            throw control.why ?? ModFailure(message: "\(name) was killed before it started")
        }

        let limit = limits.execOutputLimit
        let size = limit % 1_048_576 == 0 ? "\(limit / 1_048_576) MB" : "\(limit) bytes"
        let out = Drain()
        let err = Drain()
        out.read(stdout.fileHandleForReading, limit: limits.execOutputLimit) {
            control.kill(because: ModFailure(message: "\(name) wrote more than \(size) to stdout, so it was killed"))
        }
        err.read(stderr.fileHandleForReading, limit: limits.execOutputLimit) {
            control.kill(because: ModFailure(message: "\(name) wrote more than \(size) to stderr, so it was killed"))
        }

        let exited = DispatchSemaphore(value: 0)
        let status = Status()
        DispatchQueue.global(qos: .userInitiated).async {
            status.set(reap(group))
            exited.signal()
        }
        if exited.wait(timeout: .now() + limits.execTimeout) == .timedOut {
            control.kill(because: ModFailure(message: "\(name) ran longer than \(limits.execTimeout.formatted()) s, so it was killed"))
            exited.wait()
        }
        // What the program started may still hold its pipes after it exits: the group goes too, then.
        for drain in [out, err] where drain.done.wait(timeout: .now() + 2) == .timedOut {
            Darwin.kill(-group, SIGKILL)
            guard drain.done.wait(timeout: .now() + 2) == .success else {
                throw ModFailure(message: "\(name) exited, but something it started kept its output open")
            }
        }
        if let why = control.why { throw why }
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

    /// Waits for `pid` to exit: its raw wait status, or the errno of a failed wait.
    private static func reap(_ pid: pid_t) -> (Int32, Int32) {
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
