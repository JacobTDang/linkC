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

    /// The file's lines: the holder's pid, its token, and its command.
    private func recordLines() throws -> [String] {
        let text = try String(contentsOf: lockFile, encoding: .utf8)
        XCTAssertTrue(text.hasSuffix("\n"), "a finished record ends with a newline: \(text.debugDescription)")
        return String(text.dropLast()).components(separatedBy: "\n")
    }

    private func token(of lock: RepositoryLock, root: String? = nil) throws -> String {
        let name = RepositoryLock.tokenVariable(forRoot: root ?? self.root)
        return try XCTUnwrap(lock.environment[name], "the hold gives its command a token in \(name)")
    }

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

    func testTheHolderWritesItsPidItsTokenAndCommandIntoTheFile() async throws {
        let lock = try await acquire("swift test --filter X")
        defer { lock.release() }

        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: lock), "swift test --filter X"])
        XCTAssertFalse(try token(of: lock).isEmpty)
    }

    func testACommandThatSpansLinesIsRecordedOnOne() async throws {
        let lock = try await acquire("sh -c 'a\nb'")
        defer { lock.release() }

        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: lock), "sh -c 'a b'"])
    }

    func testEveryHoldHasATokenOfItsOwn() async throws {
        let first = try await acquire("first")
        let firstToken = try token(of: first)
        first.release()
        let second = try await acquire("second")
        defer { second.release() }

        XCTAssertNotEqual(firstToken, try token(of: second))
    }

    /// The token's variable is named for the repository, so a run that goes through two repositories keeps
    /// the token of each.
    func testTheTokenVariableIsNamedForTheRepositoryByItsHash() {
        XCTAssertEqual(RepositoryLock.tokenVariable(forRoot: "/tmp/linkc-repo"),
                       "LINKC_EXCLUSIVE_HOLD_E56886312999A0DD0193EAD27831AC245CBB2563934674E055CED3F9B3469CEF")
        XCTAssertNotEqual(RepositoryLock.tokenVariable(forRoot: "/tmp/linkc-repo"), RepositoryLock.tokenVariable(forRoot: "/tmp/other"))
    }

    func testReleasingEmptiesTheFileAndIsRepeatable() async throws {
        let lock = try await acquire()
        lock.release()
        lock.release()

        XCTAssertEqual(try Data(contentsOf: lockFile), Data())
        let again = try await acquire("second")
        defer { again.release() }
        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: again), "second"])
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
        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: lock), "second"], "the file names the new holder")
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
        try holdRaw(record: "\(gone.processIdentifier)\nsome-token\nold run\n")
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
        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: first), "first"])
        first.release()
    }

    // MARK: - Trying

    private func tryOnce(_ command: String = "swift test", environment: [String: String] = [:]) throws -> RepositoryLock.Attempt {
        try RepositoryLock.tryAcquire(root: root, command: command, in: directory, environment: environment)
    }

    func testATryTakesAFreeLockAndWritesTheRecord() throws {
        guard case .acquired(let lock) = try tryOnce("swift test") else { return XCTFail("nothing held the lock") }
        defer { lock.release() }

        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: lock), "swift test"])
        XCTAssertFalse(lock.isInsideHolder)
    }

    /// The caller's answer comes at once, whoever holds the lock: a try never waits.
    func testATryAtAHeldLockNamesTheHolderAndTakesNothing() async throws {
        let first = try await acquire("swift test")
        defer { first.release() }
        let started = ContinuousClock.now

        let attempt = try tryOnce("second")

        guard case .held(let waiting) = attempt else { return XCTFail("the lock is held: \(attempt)") }
        XCTAssertEqual(waiting, .holder(RepositoryLock.Holder(pid: getpid(), command: "swift test")))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1), "it did not wait")
        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: first), "swift test"], "the record is still the holder's")
    }

    func testATryAtALockWhoseHolderLeftNoRecordIsHeldByAnotherRun() throws {
        try holdRaw(record: nil)

        guard case .held(let waiting) = try tryOnce() else { return XCTFail("the lock is held") }

        XCTAssertEqual(waiting, .unrecorded)
    }

    func testATryDoesNotNameAProcessThatIsGone() throws {
        let gone = Process()
        gone.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try gone.run()
        gone.waitUntilExit()
        try holdRaw(record: "\(gone.processIdentifier)\nsome-token\nold run\n")

        guard case .held(let waiting) = try tryOnce() else { return XCTFail("the lock is held") }

        XCTAssertEqual(waiting, .unrecorded)
    }

    func testATryInsideTheHoldersOwnRunTakesNothingAndIsLetThrough() async throws {
        let outer = try await acquire("outer")
        defer { outer.release() }

        guard case .acquired(let inner) = try tryOnce("inner", environment: outer.environment) else {
            return XCTFail("a call inside the holder's run is let through")
        }

        XCTAssertTrue(inner.isInsideHolder)
        inner.release()
        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: outer), "outer"])
    }

    func testAHolderIsNamedByItsPidAndCommand() {
        XCTAssertEqual(RepositoryLock.Waiting.holder(RepositoryLock.Holder(pid: 1234, command: "swift test")).named, "1234 (swift test)")
        XCTAssertEqual(RepositoryLock.Waiting.unrecorded.named, "another run")
    }

    // MARK: - A run inside a run

    /// What a command run under `lock` is given, over the environment it inherited.
    private func environment(of lock: RepositoryLock, over inherited: [String: String] = [:]) -> [String: String] {
        inherited.merging(lock.environment) { _, new in new }
    }

    /// Whether a call with `environment` is let through while `outer` holds the lock, within a short time.
    private func isLetThrough(_ environment: [String: String], holding outer: RepositoryLock) async throws -> Bool {
        let locks = locks
        let finished = Flag()
        let call = Task {
            let lock = try await locks.acquire("inner", environment: environment)
            finished.set()
            return lock
        }
        let proceeded = await eventually(timeout: 1) { finished.isSet }
        if proceeded {
            try await call.value.release()
        } else {
            call.cancel()
            _ = try? await call.value
        }
        return proceeded
    }

    /// A command the holder runs may itself go through the lock (a script that calls `linkc exclusive`):
    /// the holder gives it the token of its hold in the environment, and the inner call proceeds.
    func testACallInsideTheHoldersOwnRunProceedsWithoutTheLock() async throws {
        let outer = try await acquire("outer")
        let locks = locks
        let finished = Flag()
        let call = Task {
            let lock = try await locks.acquire("inner", environment: outer.environment)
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
        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: outer), "outer"], "the inner call changed nothing")
        let probe = open(lockFile.path, O_RDWR)
        defer { close(probe) }
        XCTAssertEqual(flock(probe, LOCK_EX | LOCK_NB), -1, "the outer holder still holds the lock")
        XCTAssertEqual(errno, EWOULDBLOCK)
        outer.release()
    }

    func testATokenThatIsNotTheHoldersDoesNotLetACallThrough() async throws {
        let outer = try await acquire("outer")
        defer { outer.release() }

        let letThrough = try await isLetThrough([RepositoryLock.tokenVariable(forRoot: root): "not-the-token"], holding: outer)

        XCTAssertFalse(letThrough)
    }

    /// The pid of the holder is not a key: only the token the holder wrote in the file is.
    func testTheHoldersPidAloneDoesNotLetACallThrough() async throws {
        let outer = try await acquire("outer")
        defer { outer.release() }

        let letThrough = try await isLetThrough([RepositoryLock.tokenVariable(forRoot: root): "\(getpid())"], holding: outer)

        XCTAssertFalse(letThrough)
    }

    /// A process left over from an earlier run still has that run's token. The next holder has a new one.
    func testATokenOfAnEarlierHoldDoesNotLetACallThroughALaterHold() async throws {
        let earlier = try await acquire("earlier")
        let leftover = earlier.environment
        earlier.release()
        let later = try await acquire("later")
        defer { later.release() }

        let letThrough = try await isLetThrough(leftover, holding: later)

        XCTAssertFalse(letThrough, "the earlier run's token is not the later holder's")
    }

    /// The token is for one repository: the right value under another repository's name opens nothing.
    func testAHoldersTokenUnderAnotherRepositorysNameDoesNotLetACallThrough() async throws {
        let outer = try await acquire("outer")
        defer { outer.release() }
        let value = try token(of: outer)

        let letThrough = try await isLetThrough([RepositoryLock.tokenVariable(forRoot: "/tmp/another-repo"): value], holding: outer)

        XCTAssertFalse(letThrough)
    }

    func testATokenWithNoHolderDoesNotBypassAnythingEither() async throws {
        let earlier = try await acquire("earlier")
        let leftover = earlier.environment
        earlier.release()

        let lock = try await acquire("alone", environment: leftover)
        defer { lock.release() }

        XCTAssertFalse(lock.isInsideHolder, "nobody held the lock, so this call took it")
        XCTAssertEqual(try recordLines(), ["\(getpid())", try token(of: lock), "alone"])
    }

    /// A run in repository A runs a command in B, which runs one in A again. B's hold gives its command B's
    /// token and keeps A's, so the last call is inside A's run and goes ahead.
    func testARunThroughAnotherRepositoryAndBackIsStillInsideTheFirst() async throws {
        let otherRoot = "/tmp/linkc-other-repo"
        let holdA = try await acquire("in A")
        defer { holdA.release() }
        let envInA = environment(of: holdA)
        let holdB = try await RepositoryLock.acquire(
            root: otherRoot, command: "in B", in: directory, environment: envInA, pollInterval: .milliseconds(10))
        defer { holdB.release() }
        XCTAssertFalse(holdB.isInsideHolder, "B was free")
        let envInB = environment(of: holdB, over: envInA)

        let letThrough = try await isLetThrough(envInB, holding: holdA)

        XCTAssertTrue(letThrough, "A's token survived inside B")
        let onlyB = try await isLetThrough(holdB.environment, holding: holdA)
        XCTAssertFalse(onlyB, "B's token alone is not A's")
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
