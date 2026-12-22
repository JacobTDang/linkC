import Darwin
import Foundation

/// An exclusive lock on one repository, so two heavy runs (a full test suite in two worktrees, a
/// verification beside a worker's own run) never overlap. It is a `flock` on a file named by the
/// SHA-256 of the repository's root, in linkC's own folder: the system drops it when its holder exits
/// by any means, so a crashed holder never leaves it stuck. Both `linkc exclusive` and the app's
/// verification take it here.
///
/// The holder writes its pid, a token of its own and its command into the file. The pid and command are
/// for the notice a waiter prints; the lock is the `flock`, never the record. The token is for the
/// commands the holder runs: it gives them the token in their environment, and a `linkc exclusive` in one
/// of them, which finds its own token in the file, knows it is part of the run that holds the lock.
public final class RepositoryLock: @unchecked Sendable {
    /// Who holds a lock, as its file says.
    public struct Holder: Equatable, Sendable {
        public let pid: Int32
        public let command: String

        public init(pid: Int32, command: String) {
            self.pid = pid
            self.command = command
        }
    }

    /// What a waiter says once, when it finds the lock held.
    public enum Waiting: Equatable, Sendable {
        /// A live process holds it, and the file names it.
        case holder(Holder)
        /// Held, but the file named no live process within `unrecordedAfter`.
        case unrecorded

        /// Who holds it, as a sentence names them: "1234 (swift test)", or "another run".
        public var named: String {
            switch self {
            case .holder(let holder): return "\(holder.pid) (\(holder.command))"
            case .unrecorded: return "another run"
            }
        }
    }

    /// What one try at the lock came to.
    public enum Attempt: Sendable {
        case acquired(RepositoryLock)
        /// Held by someone else; nothing was taken or waited for.
        case held(Waiting)
    }

    /// The variable that carries the token of the hold on the repository at `root`. It is named for the
    /// repository, so a command that passes through a second repository keeps the token of the first: a
    /// run in A that runs a command in B that runs one in A again is still inside A's run.
    public static func tokenVariable(forRoot root: String) -> String {
        "LINKC_EXCLUSIVE_HOLD_" + BrowserFiles.digest(of: root).uppercased()
    }

    /// How often a waiter looks again at a held lock. A held lock is minutes long, so the delay costs nothing;
    /// what matters is that every waiter, the CLI's and a verification's, looks as often as the others, so
    /// that none of them is always last to find the lock free.
    public static let pollInterval: Duration = .milliseconds(100)
    /// How long a held lock may name no live process before a waiter says so.
    public static let unrecordedAfter: Duration = .seconds(2)

    /// Longest command, in characters, kept in the file.
    private static let commandLimit = 200

    /// True when this call took nothing: the lock is held by the run whose token the environment carried,
    /// and this call runs inside that run's command.
    public let isInsideHolder: Bool

    private let root: String
    /// This hold's token; nil for a call inside a holder, which has none of its own.
    private let token: String?
    private let state = NSLock()
    private var descriptor: Int32?

    private init(descriptor: Int32?, root: String, token: String?) {
        self.descriptor = descriptor
        self.root = root
        self.token = token
        isInsideHolder = descriptor == nil
    }

    /// What a command run under this hold is given, over the environment it inherits: the token of this
    /// hold, under the name of its repository. Empty for a call inside a holder: the command inherits the
    /// holder's token already.
    public var environment: [String: String] {
        token.map { [Self.tokenVariable(forRoot: root): $0] } ?? [:]
    }

    deinit { release() }

    /// `~/Library/Application Support/linkC/locks`.
    public static var defaultDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC", isDirectory: true)
            .appendingPathComponent("locks", isDirectory: true)
    }

    public static func lockFile(for root: String, in directory: URL) -> URL {
        directory.appendingPathComponent("\(BrowserFiles.digest(of: root)).lock", isDirectory: false)
    }

    /// Takes the lock for the repository at `root` if it is free right now, and says who holds it if it is
    /// not. Never waits. `command` is what the holder runs, for the file. `environment` is the caller's own:
    /// a token in it that is the holder's means the caller runs inside the holder's command, and the call
    /// takes nothing and returns `.acquired` at once.
    public static func tryAcquire(
        root: String, command: String, in directory: URL = defaultDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) throws -> Attempt {
        let (descriptor, file) = try openLockFile(for: root, in: directory)
        let attempt: Attempt
        do {
            attempt = try tryOnce(descriptor: descriptor, file: file, root: root, command: command, environment: environment)
        } catch {
            close(descriptor)
            throw error
        }
        // A lock that was taken keeps the descriptor; anything else gives it back.
        if case .acquired(let lock) = attempt, !lock.isInsideHolder { return attempt }
        close(descriptor)
        return attempt
    }

    /// Takes the lock for the repository at `root`, waiting for its holder when it is held. `command` is
    /// what the holder runs, for the file. `environment` is the caller's own, as for `tryAcquire`.
    /// `onWait` is called once, when the lock is found held. The wait is a poll every `pollInterval` (a
    /// held lock is minutes long, so the delay costs nothing) and ends with `CancellationError` when the
    /// calling task is cancelled.
    public static func acquire(
        root: String, command: String, in directory: URL = defaultDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pollInterval: Duration = RepositoryLock.pollInterval, unrecordedAfter: Duration = RepositoryLock.unrecordedAfter,
        onWait: @Sendable (Waiting) -> Void = { _ in }
    ) async throws -> RepositoryLock {
        let (descriptor, file) = try openLockFile(for: root, in: directory)
        var kept = false
        defer { if !kept { close(descriptor) } }

        let started = ContinuousClock.now
        var announced = false
        while true {
            switch try tryOnce(descriptor: descriptor, file: file, root: root, command: command, environment: environment) {
            case .acquired(let lock):
                // Taking nothing (inside the holder's run) leaves the descriptor to be closed here.
                kept = !lock.isInsideHolder
                return lock
            case .held(let waiting):
                if !announced {
                    if case .holder = waiting {
                        onWait(waiting)
                        announced = true
                    } else if ContinuousClock.now - started >= unrecordedAfter {
                        onWait(waiting)
                        announced = true
                    }
                }
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// Opens the lock file of the repository at `root`, making its folder.
    private static func openLockFile(for root: String, in directory: URL) throws -> (descriptor: Int32, file: URL) {
        let file = lockFile(for: root, in: directory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw LinkCError.process("linkC's lock folder \(directory.path) cannot be created — \(error.localizedDescription)")
        }
        // Not inherited by what the holder runs: a command that outlives its holder must not keep the lock.
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else {
            throw LinkCError.process("linkC's lock file \(file.path) cannot be opened — \(String(cString: strerror(errno)))")
        }
        return (descriptor, file)
    }

    /// One try at the lock on an open lock file. A taken lock owns `descriptor`; a call inside the
    /// holder's run and a held lock leave it to the caller.
    private static func tryOnce(
        descriptor: Int32, file: URL, root: String, command: String, environment: [String: String]
    ) throws -> Attempt {
        var locked = flock(descriptor, LOCK_EX | LOCK_NB)
        while locked != 0, errno == EINTR { locked = flock(descriptor, LOCK_EX | LOCK_NB) }
        if locked == 0 {
            let token = UUID().uuidString
            try record(command: command, token: token, in: descriptor, file: file)
            return .acquired(RepositoryLock(descriptor: descriptor, root: root, token: token))
        }
        let error = errno
        guard error == EWOULDBLOCK else {
            throw LinkCError.process("linkC's lock file \(file.path) cannot be locked — \(String(cString: strerror(error)))")
        }
        let held = readRecord(in: descriptor)
        if let held, let presented = environment[tokenVariable(forRoot: root)], held.token == presented {
            return .acquired(RepositoryLock(descriptor: nil, root: root, token: nil))
        }
        return .held(held.map { .holder($0.holder) } ?? .unrecorded)
    }

    /// Gives the lock up. The next holder may take it at once; calling this again does nothing.
    public func release() {
        let held: Int32? = state.withLock {
            defer { descriptor = nil }
            return descriptor
        }
        guard let held else { return }
        // The record only helps a waiter's notice, and the lock goes whether or not it can be cleared.
        if ftruncate(held, 0) != 0 {
            NSLog("[linkC lock] could not clear the holder record — %@", String(cString: strerror(errno)))
        }
        close(held)
    }

    // MARK: - The record

    private static func record(command: String, token: String, in descriptor: Int32, file: URL) throws {
        let oneLine = command.split(whereSeparator: \.isNewline).joined(separator: " ")
        let shown = oneLine.count > commandLimit ? String(oneLine.prefix(commandLimit)) + "…" : oneLine
        let bytes = Array("\(getpid())\n\(token)\n\(shown)\n".utf8)
        guard ftruncate(descriptor, 0) == 0 else {
            throw LinkCError.process("linkC's lock file \(file.path) cannot be written — \(String(cString: strerror(errno)))")
        }
        var written = 0
        while written < bytes.count {
            let count = bytes[written...].withUnsafeBytes { pwrite(descriptor, $0.baseAddress, $0.count, off_t(written)) }
            guard count > 0 else {
                throw LinkCError.process("linkC's lock file \(file.path) cannot be written — \(String(cString: strerror(errno)))")
            }
            written += count
        }
    }

    /// The live holder the file names, with its token, or nil when it names none: empty (its holder has
    /// not written yet, or released), cut short, or a pid that is gone (a holder killed before it cleared
    /// the file).
    private static func readRecord(in descriptor: Int32) -> (holder: Holder, token: String)? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        let text = String(decoding: buffer[..<count], as: UTF8.self)
        let lines = text.split(separator: "\n", maxSplits: 3, omittingEmptySubsequences: false)
        // A finished record ends with a newline after the command.
        guard lines.count == 4, let pid = Int32(lines[0]), pid > 0, !lines[1].isEmpty, lines[3].isEmpty else { return nil }
        guard kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return (Holder(pid: pid, command: String(lines[2])), String(lines[1]))
    }
}
