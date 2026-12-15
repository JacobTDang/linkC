import Darwin
import Foundation

/// An exclusive lock on one repository, so two heavy runs (a full test suite in two worktrees, a
/// verification beside a worker's own run) never overlap. It is a `flock` on a file named by the
/// SHA-256 of the repository's root, in linkC's own folder: the system drops it when its holder exits
/// by any means, so a crashed holder never leaves it stuck. Both `linkc exclusive` and the app's
/// verification take it here.
///
/// The holder writes its pid and command into the file, for the notice a waiter prints. The record is
/// only a note for people: the lock is the `flock`, never the record.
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
    }

    /// The variable a holder sets in the environment of the command it runs, to its own pid. A command
    /// that goes through the lock again (a script that calls `linkc exclusive`, a verification command
    /// that does) would otherwise wait for the run it is part of, forever.
    public static let holderVariable = "LINKC_EXCLUSIVE_HOLDER"

    /// Longest command, in characters, kept in the file.
    private static let commandLimit = 200

    /// True when this call took nothing: the lock was held by the process `holderVariable` names, and
    /// this call runs inside that holder's command.
    public let isInsideHolder: Bool

    private let state = NSLock()
    private var descriptor: Int32?

    private init(descriptor: Int32?) {
        self.descriptor = descriptor
        isInsideHolder = descriptor == nil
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

    /// Takes the lock for the repository at `root`, waiting for its holder when it is held. `command` is
    /// what the holder runs, for the file. `onWait` is called once, when the lock is found held. The wait
    /// is a poll every `pollInterval` (a held lock is minutes long, so the delay costs nothing) and ends
    /// with `CancellationError` when the calling task is cancelled.
    public static func acquire(
        root: String, command: String, in directory: URL = defaultDirectory,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        pollInterval: Duration = .milliseconds(100), unrecordedAfter: Duration = .seconds(2),
        onWait: @Sendable (Waiting) -> Void = { _ in }
    ) async throws -> RepositoryLock {
        let file = lockFile(for: root, in: directory)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw LinkCError.process("linkC's lock folder \(directory.path) cannot be created — \(error.localizedDescription)")
        }
        // Not inherited by what the holder runs: a command that outlives its holder must not keep the lock.
        let descriptor = open(file.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        guard descriptor >= 0 else {
            throw LinkCError.process("linkC's lock file \(file.path) cannot be opened — \(String(cString: strerror(errno)))")
        }
        var kept = false
        defer { if !kept { close(descriptor) } }

        let insideHolder = environment[holderVariable].flatMap { Int32($0) }
        let started = ContinuousClock.now
        var announced = false
        while true {
            if flock(descriptor, LOCK_EX | LOCK_NB) == 0 {
                try record(command: command, in: descriptor, file: file)
                kept = true
                return RepositoryLock(descriptor: descriptor)
            }
            let error = errno
            guard error == EWOULDBLOCK || error == EINTR else {
                throw LinkCError.process("linkC's lock file \(file.path) cannot be locked — \(String(cString: strerror(error)))")
            }
            let holder = readHolder(in: descriptor)
            if let holder, holder.pid == insideHolder { return RepositoryLock(descriptor: nil) }
            if !announced {
                if let holder {
                    onWait(.holder(holder))
                    announced = true
                } else if ContinuousClock.now - started >= unrecordedAfter {
                    onWait(.unrecorded)
                    announced = true
                }
            }
            try await Task.sleep(for: pollInterval)
        }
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

    private static func record(command: String, in descriptor: Int32, file: URL) throws {
        let oneLine = command.split(whereSeparator: \.isNewline).joined(separator: " ")
        let shown = oneLine.count > commandLimit ? String(oneLine.prefix(commandLimit)) + "…" : oneLine
        let bytes = Array("\(getpid())\n\(shown)\n".utf8)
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

    /// The live process the file names, or nil when it names none: empty (its holder has not written yet,
    /// or released), cut short, or a pid that is gone (a holder killed before it cleared the file).
    private static func readHolder(in descriptor: Int32) -> Holder? {
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = pread(descriptor, &buffer, buffer.count, 0)
        guard count > 0 else { return nil }
        let text = String(decoding: buffer[..<count], as: UTF8.self)
        let lines = text.split(separator: "\n", maxSplits: 2, omittingEmptySubsequences: false)
        // A finished record ends with a newline after the command.
        guard lines.count == 3, let pid = Int32(lines[0]), pid > 0 else { return nil }
        guard kill(pid, 0) == 0 || errno == EPERM else { return nil }
        return Holder(pid: pid, command: String(lines[1]))
    }
}
