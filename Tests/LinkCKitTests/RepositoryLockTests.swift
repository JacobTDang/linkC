import XCTest
@testable import LinkCKit

/// The per-repository lock, on real files and real `flock`s. A second open of the same file in this
/// process conflicts with the first like another process would, so one process stands in for both
/// sides; the tests that need a real second process are in ExclusiveCommandTests.
final class RepositoryLockTests: XCTestCase {
    private var directory: URL!
    private var heldDescriptors: [Int32] = []

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-locks-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        for descriptor in heldDescriptors { close(descriptor) }
        try? FileManager.default.removeItem(at: directory)
    }

    private let root = "/tmp/linkc-repo"

    /// What a test task needs of the fixture, so a task captures this and not the test case.
    private struct Locks: Sendable {
        let root: String
        let directory: URL

        func acquire(
            _ command: String = "swift test", environment: [String: String] = [:],
            unrecordedAfter: Duration = .seconds(5), onWait: @escaping @Sendable (RepositoryLock.Waiting) -> Void = { _ in }
        ) async throws -> RepositoryLock {
            try await RepositoryLock.acquire(
                root: root, command: command, in: directory, environment: environment,
                pollInterval: .milliseconds(10), unrecordedAfter: unrecordedAfter, onWait: onWait)
        }
    }

    private var locks: Locks { Locks(root: root, directory: directory) }

    private func acquire(
        _ command: String = "swift test", environment: [String: String] = [:],
        unrecordedAfter: Duration = .seconds(5), onWait: @escaping @Sendable (RepositoryLock.Waiting) -> Void = { _ in }
    ) async throws -> RepositoryLock {
        try await locks.acquire(command, environment: environment, unrecordedAfter: unrecordedAfter, onWait: onWait)
    }

    private var lockFile: URL { RepositoryLock.lockFile(for: root, in: directory) }

    /// Holds the lock file the way another holder would, with `record` written into it.
    private func holdRaw(record: String?) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let descriptor = open(lockFile.path, O_RDWR | O_CREAT, 0o644)
        guard descriptor >= 0 else { return XCTFail("the lock file could not be opened: errno \(errno)") }
        heldDescriptors.append(descriptor)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0, "the test's own hold on the lock file")
        if let record { XCTAssertEqual(write(descriptor, record, record.utf8.count), record.utf8.count) }
    }

    private func eventually(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [RepositoryLock.Waiting] = []
        func add(_ waiting: RepositoryLock.Waiting) { lock.withLock { items.append(waiting) } }
        var all: [RepositoryLock.Waiting] { lock.withLock { items } }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    // MARK: - The file

    /// sha256("/tmp/linkc-repo"), from `shasum -a 256`.
    func testTheLockFileIsNamedByTheSHA256OfTheRoot() {
        XCTAssertEqual(RepositoryLock.lockFile(for: "/tmp/linkc-repo", in: directory),
                       directory.appendingPathComponent("e56886312999a0dd0193ead27831ac245cbb2563934674e055ced3f9b3469cef.lock"))
    }

    func testTheLocksLiveInLinkCsApplicationSupportFolder() {
        let expected = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("linkC", isDirectory: true).appendingPathComponent("locks", isDirectory: true)
        XCTAssertEqual(RepositoryLock.defaultDirectory, expected)
    }

    func testTheHolderWritesItsPidAndCommandIntoTheFile() async throws {
        let lock = try await acquire("swift test --filter X")
        defer { lock.release() }

        XCTAssertEqual(try String(contentsOf: lockFile, encoding: .utf8), "\(getpid())\nswift test --filter X\n")
    }

    func testACommandThatSpansLinesIsRecordedOnOne() async throws {
        let lock = try await acquire("sh -c 'a\nb'")
        defer { lock.release() }

        XCTAssertEqual(try String(contentsOf: lockFile, encoding: .utf8), "\(getpid())\nsh -c 'a b'\n")
    }

    func testReleasingEmptiesTheFileAndIsRepeatable() async throws {
        let lock = try await acquire()
        lock.release()
        lock.release()

        XCTAssertEqual(try Data(contentsOf: lockFile), Data())
        let again = try await acquire("second")
        defer { again.release() }
        XCTAssertEqual(try String(contentsOf: lockFile, encoding: .utf8), "\(getpid())\nsecond\n")
    }

    // MARK: - Waiting

    func testASecondHolderWaitsForTheFirstToRelease() async throws {
        let first = try await acquire("first")
        let waiting = Recorder()
        let acquired = Flag()
        let locks = locks
        let second = Task {
            let lock = try await locks.acquire("second") { waiting.add($0) }
            acquired.set()
            return lock
        }

        let noticed = await eventually { !waiting.all.isEmpty }
        XCTAssertTrue(noticed, "the second holder said it was waiting")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(acquired.isSet, "it does not run while the first holds the lock")

        first.release()
        let lock = try await second.value
        defer { lock.release() }
        XCTAssertTrue(acquired.isSet)
        XCTAssertEqual(try String(contentsOf: lockFile, encoding: .utf8), "\(getpid())\nsecond\n", "the file names the new holder")
    }

    func testTheWaiterNamesTheHolderOnceHoweverLongItWaits() async throws {
        let first = try await acquire("swift test")
        let waiting = Recorder()
        let locks = locks
        let second = Task { try await locks.acquire("second") { waiting.add($0) } }

        _ = await eventually { !waiting.all.isEmpty }
        try await Task.sleep(for: .milliseconds(200))
        first.release()
        try await second.value.release()

        XCTAssertEqual(waiting.all, [.holder(RepositoryLock.Holder(pid: getpid(), command: "swift test"))])
    }

    func testAHolderWhoseRecordNeverAppearsIsReportedAsUnrecordedAfterTheDeadline() async throws {
        try holdRaw(record: nil)
        let waiting = Recorder()
        let locks = locks
        let waiter = Task { try await locks.acquire(unrecordedAfter: .milliseconds(50)) { waiting.add($0) } }

        let said = await eventually { !waiting.all.isEmpty }
        waiter.cancel()
        _ = try? await waiter.value

        XCTAssertTrue(said)
        XCTAssertEqual(waiting.all, [.unrecorded])
    }

    /// A holder killed before it could clear its record leaves its pid in the file; the next holder
    /// writes its own, but a waiter that reads in between must not name a process that is gone.
    func testARecordOfAProcessThatIsGoneIsNotNamed() async throws {
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        try holdRaw(record: "\(gone.processIdentifier)\nold run\n")
        let waiting = Recorder()
        let locks = locks
        let waiter = Task { try await locks.acquire(unrecordedAfter: .milliseconds(50)) { waiting.add($0) } }

        _ = await eventually { !waiting.all.isEmpty }
        waiter.cancel()
        _ = try? await waiter.value

        XCTAssertEqual(waiting.all, [.unrecorded])
    }

    func testAWaitingHolderStopsWhenItsTaskIsCancelledAndTheLockStaysWithTheFirst() async throws {
        let first = try await acquire("first")
        let locks = locks
        let waiter = Task { try await locks.acquire("second") }
        try await Task.sleep(for: .milliseconds(50))

        waiter.cancel()

        do {
            _ = try await waiter.value
            XCTFail("a cancelled wait must not hand out the lock")
        } catch is CancellationError {
        }
        XCTAssertEqual(try String(contentsOf: lockFile, encoding: .utf8), "\(getpid())\nfirst\n")
        first.release()
    }

    // MARK: - A run inside a run

    /// A command the holder runs may itself go through the lock (a script that calls `linkc exclusive`):
    /// the holder says so in the environment it gives the command, and the inner call proceeds.
    func testACallInsideTheHoldersOwnRunProceedsWithoutTheLock() async throws {
        let outer = try await acquire("outer")
        let locks = locks
        let finished = Flag()
        let call = Task {
            let lock = try await locks.acquire("inner", environment: [RepositoryLock.holderVariable: "\(getpid())"])
            finished.set()
            return lock
        }

        let proceeded = await eventually(timeout: 2) { finished.isSet }
        guard proceeded else {
            call.cancel()
            outer.release()
            return XCTFail("the call inside the holder's run waited for the holder")
        }
        let inner = try await call.value
        XCTAssertTrue(inner.isInsideHolder)
        XCTAssertFalse(outer.isInsideHolder)
        inner.release()
        XCTAssertEqual(try String(contentsOf: lockFile, encoding: .utf8), "\(getpid())\nouter\n", "the inner call changed nothing")
        let probe = open(lockFile.path, O_RDWR)
        defer { close(probe) }
        XCTAssertEqual(flock(probe, LOCK_EX | LOCK_NB), -1, "the outer holder still holds the lock")
        XCTAssertEqual(errno, EWOULDBLOCK)
        outer.release()
    }

    func testAHolderVariableNamingSomeoneElseDoesNotLetACallThrough() async throws {
        let outer = try await acquire("outer")
        let acquired = Flag()
        let locks = locks
        let inner = Task {
            let lock = try await locks.acquire("inner", environment: [RepositoryLock.holderVariable: "1"])
            acquired.set()
            return lock
        }

        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(acquired.isSet, "pid 1 is not the holder")
        inner.cancel()
        _ = try? await inner.value
        outer.release()
    }

    func testAHolderVariableWithNoHolderDoesNotBypassAnythingEither() async throws {
        let lock = try await acquire("alone", environment: [RepositoryLock.holderVariable: "\(getpid())"])
        defer { lock.release() }

        XCTAssertFalse(lock.isInsideHolder, "nobody held the lock, so this call took it")
        XCTAssertEqual(try String(contentsOf: lockFile, encoding: .utf8), "\(getpid())\nalone\n")
    }

    // MARK: - Failing loudly

    func testAFolderThatCannotBeCreatedIsAnError() async throws {
        let blocker = directory.appendingPathComponent("file")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: blocker)

        do {
            _ = try await RepositoryLock.acquire(root: root, command: "x", in: blocker.appendingPathComponent("locks"),
                                                 environment: [:])
            XCTFail("a lock folder under a file cannot exist")
        } catch {
            XCTAssertTrue("\(error)".contains(blocker.path), "the error names the folder: \(error)")
        }
    }
}
