import SwiftTerm
import XCTest
@testable import LinkCKit

/// `linkc exclusive`: how its arguments are read, and what the built `linkc-cli` does with real
/// processes, real git repositories and the real lock.
final class ExclusiveCommandTests: XCTestCase {
    // MARK: - Arguments

    func testTheCommandFollowsTheDashes() throws {
        XCTAssertEqual(try ExclusiveCommand.parse(["--", "swift", "test"]), .run(command: "swift", arguments: ["test"]))
    }

    func testTheDashesAreOptional() throws {
        XCTAssertEqual(try ExclusiveCommand.parse(["swift", "test"]), .run(command: "swift", arguments: ["test"]))
    }

    func testOptionsAfterTheCommandBelongToTheCommand() throws {
        XCTAssertEqual(try ExclusiveCommand.parse(["swift", "test", "--filter", "X", "-h", "--"]),
                       .run(command: "swift", arguments: ["test", "--filter", "X", "-h", "--"]))
    }

    func testACommandThatStartsWithADashNeedsTheDashes() throws {
        XCTAssertEqual(try ExclusiveCommand.parse(["--", "-x", "--help"]), .run(command: "-x", arguments: ["--help"]))
        XCTAssertThrowsError(try ExclusiveCommand.parse(["-x"])) { error in
            XCTAssertTrue("\(error)".contains("unknown option -x"), "\(error)")
        }
    }

    func testHelp() throws {
        XCTAssertEqual(try ExclusiveCommand.parse(["--help"]), .help)
        XCTAssertEqual(try ExclusiveCommand.parse(["-h"]), .help)
        XCTAssertEqual(try ExclusiveCommand.parse(["--", "--help"]), .run(command: "--help", arguments: []))
    }

    func testAMissingCommandIsAUsageError() {
        for arguments in [[], ["--"], [""]] as [[String]] {
            XCTAssertThrowsError(try ExclusiveCommand.parse(arguments), "\(arguments)") { error in
                XCTAssertTrue("\(error)".contains("needs a command"), "\(error)")
            }
        }
    }

    func testTheExitStatusIsWhatAShellReports() {
        XCTAssertEqual(ExclusiveCommand.exitStatus(of: 0), 0)
        XCTAssertEqual(ExclusiveCommand.exitStatus(of: 7 << 8), 7)
        XCTAssertEqual(ExclusiveCommand.exitStatus(of: SIGTERM), 128 + SIGTERM)
        XCTAssertEqual(ExclusiveCommand.exitStatus(of: SIGKILL), 128 + SIGKILL)
    }

    func testACommandIsFoundOnThePathOrByItsOwnPath() throws {
        let folder = try makeFolder()
        let tool = folder.appendingPathComponent("tool")
        try "#!/bin/sh\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        let plain = folder.appendingPathComponent("plain")
        try "x".write(to: plain, atomically: true, encoding: .utf8)

        XCTAssertEqual(try ExclusiveCommand.resolve("tool", in: "/", searching: "/nowhere:\(folder.path)").get(), tool.path)
        XCTAssertEqual(try ExclusiveCommand.resolve("./tool", in: folder.path, searching: "").get(), "\(folder.path)/./tool")
        XCTAssertEqual(try ExclusiveCommand.resolve(tool.path, in: "/", searching: nil).get(), tool.path)
        XCTAssertEqual(try ExclusiveCommand.resolve("sh", in: "/", searching: nil).get(), "/bin/sh", "with no PATH, execvp's default")
        for (command, path) in [("plain", folder.path), ("nothing", folder.path)] {
            XCTAssertThrowsError(try ExclusiveCommand.resolve(command, in: "/", searching: path).get(), command)
        }
    }

    // MARK: - The built command

    private var folders: [URL] = []
    private var runs: [Run] = []
    private var pidFiles: [URL] = []
    private var lockedRoots: [String] = []

    override func tearDown() {
        // A run still going is asked to stop first, which ends the command it started; a run killed outright
        // leaves its command behind, so those are ended by the pid files below.
        for run in runs where run.process.isRunning { kill(run.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(5)
        while runs.contains(where: { $0.process.isRunning }), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        for run in runs where run.process.isRunning { kill(run.pid, SIGKILL) }
        for terminal in terminals where terminal.exitCode == nil && terminal.pid > 0 { kill(terminal.pid, SIGKILL) }
        for pty in ptys { pty.end() }
        for file in pidFiles {
            if let text = try? String(contentsOf: file, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                kill(pid, SIGKILL)
            }
        }
        for root in lockedRoots {
            try? FileManager.default.removeItem(at: RepositoryLock.lockFile(for: root, in: RepositoryLock.defaultDirectory))
        }
        for folder in folders { try? FileManager.default.removeItem(at: folder) }
    }

    private func makeFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-exclusive-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        folders.append(folder)
        return folder
    }

    /// A git repository with one commit, and the root the lock is named for.
    private func makeRepository() throws -> (folder: URL, root: String) {
        let folder = try makeFolder().appendingPathComponent("repo", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try git(["init", "-q"], in: folder)
        try git(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"], in: folder)
        let root = ProjectPath.canonical(folder.path)
        lockedRoots.append(root)
        return (folder, root)
    }

    private func git(_ arguments: [String], in folder: URL) throws {
        let path = try XCTUnwrap(GitClient.resolveGit(), "git was not found")
        let result = try LiveProcessRunner.runCapturingSync(executable: path, args: ["-C", folder.path] + arguments, cwd: nil, timeout: 30)
        XCTAssertEqual(result.status, 0, "git \(arguments): \(result.stderr)")
    }

    /// Under the thread sanitizer a signal's handler runs only at the next call the sanitizer watches, and linkc's
    /// main thread waits in a run loop, which makes none: a signal sent to linkc does not reach it.
    private func skipWhereSignalsWait() throws {
        let sanitizer = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "__tsan_init")
        try XCTSkipIf(sanitizer != nil, "the thread sanitizer holds back signals sent to linkc")
    }

    private func cli() throws -> URL {
        let url = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("linkc-cli")
        return try XCTUnwrap(FileManager.default.isExecutableFile(atPath: url.path) ? url : nil,
                             "linkc-cli was not built next to the tests: \(url.path)")
    }

    /// One `linkc-cli exclusive ...` process, its output captured as it arrives.
    private final class Run: @unchecked Sendable {
        let process = Process()
        private let lock = NSLock()
        private var out = Data()
        private var err = Data()
        private var open = 2
        private let input = Pipe()

        init(executable: URL, arguments: [String], in folder: URL, environment: [String: String]? = nil, inOwnProcessGroup: Bool = false) {
            if inOwnProcessGroup {
                // Moves to a group of its own, then becomes the command: the same process, outside a terminal's
                // foreground group however the tests were started.
                process.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
                process.arguments = ["-e", "setpgrp(0, 0); exec { $ARGV[0] } @ARGV", executable.path] + arguments
            } else {
                process.executableURL = executable
                process.arguments = arguments
            }
            process.currentDirectoryURL = folder
            if let environment { process.environment = environment }
            process.standardInput = input
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe
            outPipe.fileHandleForReading.readabilityHandler = { [unowned self] in self.read($0, into: \.out) }
            errPipe.fileHandleForReading.readabilityHandler = { [unowned self] in self.read($0, into: \.err) }
        }

        private func read(_ handle: FileHandle, into keyPath: ReferenceWritableKeyPath<Run, Data>) {
            let data = handle.availableData
            lock.withLock {
                if data.isEmpty {
                    handle.readabilityHandler = nil
                    open -= 1
                } else {
                    self[keyPath: keyPath].append(data)
                }
            }
        }

        var stdout: String { lock.withLock { String(decoding: out, as: UTF8.self) } }
        var stderr: String { lock.withLock { String(decoding: err, as: UTF8.self) } }
        var pid: Int32 { process.processIdentifier }
        private var drained: Bool { lock.withLock { open == 0 } }

        func send(_ text: String) throws {
            try input.fileHandleForWriting.write(contentsOf: Data(text.utf8))
        }

        func closeInput() throws { try input.fileHandleForWriting.close() }

        /// The exit status, or nil when it has not ended within `seconds`. A process a signal ended reports 128 + it.
        func status(within seconds: TimeInterval = 30) async -> Int32? {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if !process.isRunning, drained {
                    return process.terminationReason == .uncaughtSignal ? 128 + process.terminationStatus : process.terminationStatus
                }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return nil
        }
    }

    /// `environment` is added to this process's own, as a command that kept a token from an earlier run has it.
    private func start(_ arguments: [String], in folder: URL, environment: [String: String]? = nil, inOwnProcessGroup: Bool = false) throws -> Run {
        let inherited = environment.map { ProcessInfo.processInfo.environment.merging($0) { _, new in new } }
        let run = Run(executable: try cli(), arguments: ["exclusive"] + arguments, in: folder, environment: inherited,
                      inOwnProcessGroup: inOwnProcessGroup)
        runs.append(run)
        try run.process.run()
        return run
    }

    private func eventually(timeout: TimeInterval = 30, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// `sh -c` that writes its pid to `pidFile`, then `script`.
    private func shell(_ script: String, pidFile: URL? = nil) -> [String] {
        guard let pidFile else { return ["--", "/bin/sh", "-c", script] }
        pidFiles.append(pidFile)
        // Moved into place, so that a file that is there has the pid in it.
        return ["--", "/bin/sh", "-c", "echo $$ > '\(pidFile.path).new'; mv '\(pidFile.path).new' '\(pidFile.path)'; \(script)"]
    }

    private func exists(_ file: URL) -> Bool { FileManager.default.fileExists(atPath: file.path) }

    func testItExitsWithTheCommandsStatus() async throws {
        let repo = try makeRepository()

        let run = try start(shell("exit 7"), in: repo.folder)

        let status = await run.status()
        XCTAssertEqual(status, 7, run.stderr)
    }

    func testTheCommandGetsItsArgumentsAsTheyAreWithNoShell() async throws {
        let repo = try makeRepository()

        let run = try start(["--", "/bin/echo", "$HOME", "a;b", "*", "two words"], in: repo.folder)

        let status = await run.status()
        XCTAssertEqual(status, 0, run.stderr)
        XCTAssertEqual(run.stdout, "$HOME a;b * two words\n")
    }

    func testStandardInputAndOutputPassThrough() async throws {
        let repo = try makeRepository()

        let run = try start(["--", "/bin/cat"], in: repo.folder)
        try run.send("typed in\n")
        try run.closeInput()

        let status = await run.status()
        XCTAssertEqual(status, 0, run.stderr)
        XCTAssertEqual(run.stdout, "typed in\n")
    }

    func testACommandEndedByASignalExitsWith128PlusTheSignal() async throws {
        let repo = try makeRepository()

        let run = try start(shell("kill -TERM $$"), in: repo.folder)

        let status = await run.status()
        XCTAssertEqual(status, 143, run.stderr)
    }

    func testACommandThatIsNotThereExits127WithAMessage() async throws {
        let repo = try makeRepository()

        let run = try start(["--", "linkc-no-such-command"], in: repo.folder)

        let status = await run.status()
        XCTAssertEqual(status, 127)
        XCTAssertEqual(run.stderr, "linkc exclusive: linkc-no-such-command: command not found\n")
    }

    func testACommandThatCannotStartDoesNotWaitForTheLock() async throws {
        let repo = try makeRepository()
        let started = repo.folder.deletingLastPathComponent().appendingPathComponent("started")
        let holder = try start(shell("touch '\(started.path)'; exec sleep 120"), in: repo.folder)
        let held = await eventually { self.exists(started) }
        XCTAssertTrue(held, "the first run started: \(holder.stderr)")

        let run = try start(["--", "linkc-no-such-command"], in: repo.folder)

        let status = await run.status(within: 10)
        XCTAssertEqual(status, 127, "it did not wait for the holder: \(run.stderr)")
    }

    func testOutsideAGitRepositoryItExits2WithAMessage() async throws {
        let folder = try makeFolder()

        let run = try start(["--", "/usr/bin/true"], in: folder)

        let status = await run.status()
        XCTAssertEqual(status, 2)
        XCTAssertEqual(run.stderr, "linkc exclusive: \(ProjectPath.canonical(folder.path)) is not in a git repository\n")
    }

    func testNoCommandExits2WithTheUsage() async throws {
        let repo = try makeRepository()

        let run = try start([], in: repo.folder)

        let status = await run.status()
        XCTAssertEqual(status, 2)
        XCTAssertTrue(run.stderr.hasPrefix("linkc exclusive: needs a command to run\n\nUsage: linkc exclusive"), run.stderr)
    }

    func testHelpIsPrintedAndExitsZero() async throws {
        let repo = try makeRepository()

        let run = try start(["--help"], in: repo.folder)

        let status = await run.status()
        XCTAssertEqual(status, 0)
        XCTAssertEqual(run.stdout, ExclusiveCommand.usage + "\n")
    }

    // MARK: Holding the lock

    func testASecondRunWaitsForTheFirstAndNamesIt() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let started = sandbox.appendingPathComponent("started")
        let ran = sandbox.appendingPathComponent("ran")
        let holderScript = "touch '\(started.path)'; exec sleep 120"
        let holder = try start(shell(holderScript), in: repo.folder)
        let held = await eventually { self.exists(started) }
        XCTAssertTrue(held, "the first run started: \(holder.stderr)")

        let waiter = try start(shell("touch '\(ran.path)'"), in: repo.folder)

        let said = await eventually { !waiter.stderr.isEmpty }
        XCTAssertTrue(said, "the second run said it waits")
        XCTAssertEqual(waiter.stderr, "linkc exclusive: waiting for \(holder.pid) (/bin/sh -c \(holderScript)) in \(repo.root)\n")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(exists(ran), "the second command does not run while the first holds the lock")
        XCTAssertTrue(waiter.process.isRunning)

        kill(holder.pid, SIGTERM)

        let holderStatus = await holder.status()
        XCTAssertEqual(holderStatus, 143, "the signal went to the command, which ended it")
        let waiterStatus = await waiter.status()
        XCTAssertEqual(waiterStatus, 0, waiter.stderr)
        XCTAssertTrue(exists(ran), "the second command ran once the first had ended")
        XCTAssertEqual(waiter.stderr.components(separatedBy: "\n").filter { !$0.isEmpty }.count, 1, "it said so once")
    }

    func testTheLockFileNamesTheHolder() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let started = repo.folder.deletingLastPathComponent().appendingPathComponent("started")
        let holder = try start(["--", "/bin/sh", "-c", "touch '\(started.path)'; exec sleep 120"], in: repo.folder)
        let held = await eventually { self.exists(started) }
        XCTAssertTrue(held, "the run started: \(holder.stderr)")

        let file = RepositoryLock.lockFile(for: repo.root, in: RepositoryLock.defaultDirectory)
        let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 4, "pid, token, command, and the newline that ends it: \(lines)")
        XCTAssertEqual(lines.first, "\(holder.pid)")
        XCTAssertFalse(lines.dropFirst().first?.isEmpty ?? true, "the token is written")
        XCTAssertEqual(lines.dropFirst(2).first, "/bin/sh -c touch '\(started.path)'; exec sleep 120")
        kill(holder.pid, SIGTERM)
        _ = await holder.status()
        XCTAssertEqual(try Data(contentsOf: file), Data(), "a finished run clears it")
    }

    /// The lock goes with its holder, however it ends, even while what it ran is still alive.
    func testAHolderKilledOutrightLeavesTheLockFree() async throws {
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let pidFile = sandbox.appendingPathComponent("pid")
        let holder = try start(shell("exec sleep 120", pidFile: pidFile), in: repo.folder)
        let held = await eventually { self.exists(pidFile) }
        XCTAssertTrue(held, "the run started: \(holder.stderr)")

        let orphan = try XCTUnwrap(Int32(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)),
                                   "the command wrote its pid")
        kill(holder.pid, SIGKILL)
        // Only its end is waited for: the command it started lives on with the output pipes, so they never close.
        let ended = await eventually { !holder.process.isRunning }
        XCTAssertTrue(ended, "the killed run is gone")

        let waiter = try start(["--", "/usr/bin/true"], in: repo.folder)
        let status = await waiter.status(within: 15)
        XCTAssertEqual(status, 0, "the second run took the lock the killed one held: \(waiter.stderr)")
        XCTAssertEqual(kill(orphan, 0), 0, "the command the killed run started is still running: the lock went with its holder")
        kill(orphan, SIGKILL)
    }

    func testASignalSentToItReachesTheCommand() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let ready = sandbox.appendingPathComponent("ready")
        let caught = sandbox.appendingPathComponent("caught")
        let holder = try start(shell("trap 'touch \"\(caught.path)\"; exit 5' TERM; touch '\(ready.path)'; while :; do sleep 0.05; done"),
                               in: repo.folder)
        let up = await eventually { self.exists(ready) }
        XCTAssertTrue(up, "the command started: \(holder.stderr)")

        kill(holder.pid, SIGTERM)

        let status = await holder.status()
        XCTAssertEqual(status, 5, "the command handled the signal and its own status came back: \(holder.stderr)")
        XCTAssertTrue(exists(caught))
    }

    /// Sent to linkc alone, not by a terminal: linkc is in a group of its own, so the terminal's own signals
    /// cannot have reached the command.
    func testHangupAndInterruptArePassedOnToo() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        for (signal, status) in [(SIGHUP, Int32(6)), (SIGINT, Int32(7))] {
            let ready = sandbox.appendingPathComponent("ready-\(signal)")
            let holder = try start(shell("trap 'exit 6' HUP; trap 'exit 7' INT; touch '\(ready.path)'; while :; do sleep 0.05; done"),
                                   in: repo.folder, inOwnProcessGroup: true)
            let up = await eventually { self.exists(ready) }
            XCTAssertTrue(up, "the command started: \(holder.stderr)")

            kill(holder.pid, signal)

            let got = await holder.status()
            XCTAssertEqual(got, status, "signal \(signal): \(holder.stderr)")
        }
    }

    func testEveryWorktreeOfARepositoryHoldsTheSameLock() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let worktree = repo.folder.deletingLastPathComponent().appendingPathComponent("wt", isDirectory: true)
        try git(["worktree", "add", "-q", worktree.path], in: repo.folder)
        let started = repo.folder.deletingLastPathComponent().appendingPathComponent("started")
        let holder = try start(shell("touch '\(started.path)'; exec sleep 120"), in: repo.folder)
        let held = await eventually { self.exists(started) }
        XCTAssertTrue(held, "the run started: \(holder.stderr)")

        let waiter = try start(["--", "/usr/bin/true"], in: worktree)

        let said = await eventually { !waiter.stderr.isEmpty }
        XCTAssertTrue(said)
        XCTAssertTrue(waiter.stderr.hasPrefix("linkc exclusive: waiting for \(holder.pid) ("), waiter.stderr)
        XCTAssertTrue(waiter.stderr.hasSuffix(") in \(repo.root)\n"), "the root is the main checkout's: \(waiter.stderr)")
        kill(holder.pid, SIGTERM)
        let status = await waiter.status()
        XCTAssertEqual(status, 0, waiter.stderr)
    }

    func testARunInsideARunDoesNotWaitForItself() async throws {
        let repo = try makeRepository()

        let run = try start(["--", try cli().path, "exclusive", "--", "/bin/echo", "inner"], in: repo.folder)

        let status = await run.status(within: 15)
        XCTAssertEqual(status, 0, "a run inside a run waits for no one: \(run.stderr)")
        XCTAssertEqual(run.stdout, "inner\n")
        XCTAssertEqual(run.stderr, "")
    }

    // MARK: Signals and the terminal

    private func note(_ number: Int32, from sender: pid_t = 4242) -> SignalCourse.Note { SignalCourse.Note(number: number, sender: sender) }

    private func context(foreground: Bool = false, leader: pid_t = 100, leadsSession: Bool = false) -> SignalCourse.Context {
        SignalCourse.Context(foreground: foreground, sessionLeader: leader, leadsSession: leadsSession)
    }

    /// A terminal's Ctrl-C and Ctrl-backslash go to its whole foreground group, which holds the command as well
    /// as linkc: in the foreground neither is passed on, or the command would have each twice. A `kill -INT`
    /// of linkc alone looks the same to linkc, and is lost there: the one limit. Anywhere else the terminal
    /// sent nothing, and both are passed on.
    func testACtrlCInTheForegroundIsNotPassedOnAgainAndElsewhereIs() {
        for number in [SIGINT, SIGQUIT] {
            XCTAssertFalse(SignalCourse.passesOn(note(number), context(foreground: true)), "signal \(number) in the foreground")
            XCTAssertTrue(SignalCourse.passesOn(note(number), context(foreground: false)), "signal \(number) with the group in the background or no terminal")
        }
    }

    /// A hangup reaches linkc from the session's leader when the leader ends, and the foreground group, the
    /// command included, has it at the same time. When linkc leads the session it is the kernel's only target.
    func testAHangupFromTheSessionLeaderIsNotPassedOnButAnyOtherIs() {
        XCTAssertFalse(SignalCourse.passesOn(note(SIGHUP, from: 100), context(leader: 100)), "from the leader that ended")
        XCTAssertTrue(SignalCourse.passesOn(note(SIGHUP, from: 4242), context(leader: 100)), "from anyone else: a kill of linkc alone")
        XCTAssertTrue(SignalCourse.passesOn(note(SIGHUP, from: 4242), context(leader: 555, leadsSession: true)), "linkc leads: the terminal's hangup")
        XCTAssertTrue(SignalCourse.passesOn(note(SIGHUP, from: 100), context(leader: 555, leadsSession: true)), "linkc leads, whoever sent it")
    }

    func testTerminateIsAlwaysPassedOn() {
        for foreground in [true, false] {
            XCTAssertTrue(SignalCourse.passesOn(note(SIGTERM), context(foreground: foreground)), "a terminal never sends it")
            XCTAssertTrue(SignalCourse.passesOn(note(SIGTERM, from: 100), context(foreground: foreground, leader: 100)))
        }
    }

    /// Before the command exists there is nothing to pass a signal to: the first one stops the run, whoever
    /// sent it, and the start learns of it.
    func testASignalBeforeTheStartStopsTheRun() {
        for number in [SIGINT, SIGQUIT, SIGHUP, SIGTERM] {
            var course = SignalCourse()
            XCTAssertEqual(course.received(note(number)), .stopTheRun, "signal \(number)")
            XCTAssertEqual(course.stopRequest, number)
            XCTAssertEqual(course.beginStart(), number, "the command does not start")
            XCTAssertEqual(course.received(note(SIGTERM)), .nothing, "the run is already stopping")
            XCTAssertEqual(course.stopRequest, number, "the first signal is the one the status reports")
        }
    }

    func testWithNoSignalBeforeTheStartTheCommandStartsAndKeepsWhatComesWhileItStarts() {
        var course = SignalCourse()
        XCTAssertNil(course.beginStart())
        XCTAssertEqual(course.received(note(SIGTERM)), .nothing, "kept")
        XCTAssertEqual(course.received(note(SIGINT)), .nothing, "kept")
        XCTAssertNil(course.stopRequest, "a signal while it starts does not stop the start")
        XCTAssertEqual(course.started(pid: 777), [note(SIGTERM), note(SIGINT)], "in order")
        XCTAssertEqual(course.started(pid: 777), [], "once")
    }

    func testOnceTheCommandRunsASignalIsJudgedForItAndAfterItEndsForNobody() {
        var course = SignalCourse()
        XCTAssertNil(course.beginStart())
        _ = course.started(pid: 777)
        XCTAssertEqual(course.received(note(SIGINT)), .consider(note(SIGINT), 777))
        XCTAssertTrue(course.isRunning(777))
        course.ended()
        XCTAssertFalse(course.isRunning(777), "its pid may be anyone's")
        XCTAssertEqual(course.received(note(SIGINT)), .nothing)
    }

    /// The real handler: a signal sent to the process before the start is seen by the forwarder, ends the
    /// wait for the lock, and the start finds it.
    func testASignalBeforeTheStartIsSeenByTheHandlerAndEndsTheWait() async throws {
        let forwarder = SignalForwarder(for: [SIGUSR2])
        defer { forwarder.stop() }
        let stopped = Flag()
        forwarder.onStopRequest { stopped.set() }

        kill(getpid(), SIGUSR2)

        let seen = await eventually { forwarder.stopRequest == SIGUSR2 }
        XCTAssertTrue(seen, "the handler reported the signal")
        let told = await eventually { stopped.isSet }
        XCTAssertTrue(told, "the wait was told to end")
        XCTAssertEqual(forwarder.beginSpawn(), SIGUSR2, "the command does not start")
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.withLock { value = true } }
        var isSet: Bool { lock.withLock { value } }
    }

    /// A child of linkc on a pseudo-terminal, as a user's shell runs it: a session of its own with the
    /// terminal as its controlling terminal, and linkc in its foreground group.
    private final class TerminalRun: LocalProcessDelegate, @unchecked Sendable {
        private let lock = NSLock()
        private var text = Data()
        private var exit: Int32??
        private var process: LocalProcess?
        private let queue = DispatchQueue(label: "exclusive-tests.terminal")

        func start(executable: String, arguments: [String], in folder: URL) {
            let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
            let started = LocalProcess(delegate: self, dispatchQueue: queue)
            lock.withLock { process = started }
            started.startProcess(executable: executable, args: arguments, environment: environment, currentDirectory: folder.path)
        }

        var pid: pid_t { lock.withLock { process?.shellPid ?? 0 } }
        var output: String { lock.withLock { String(decoding: text, as: UTF8.self) } }
        /// nil while it runs; the status the terminal's child ended with after.
        var exitCode: Int32?? { lock.withLock { exit } }

        /// What typing `bytes` at the terminal sends.
        func type(_ bytes: [UInt8]) { lock.withLock { process }?.send(data: bytes[...]) }

        func processTerminated(_ source: LocalProcess, exitCode: Int32?) { lock.withLock { exit = .some(exitCode) } }
        func dataReceived(slice: ArraySlice<UInt8>) { lock.withLock { text.append(contentsOf: slice) } }
        func getWindowSize() -> winsize { winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0) }
    }

    private var terminals: [TerminalRun] = []

    /// One Ctrl-C at a terminal gives the command one SIGINT: the terminal sends it to the command, and
    /// linkc does not send it again. A command that counts what it is sent shows how many arrived.
    func testOneCtrlCAtTheTerminalReachesTheCommandOnce() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let ready = sandbox.appendingPathComponent("ready")
        let counts = sandbox.appendingPathComponent("counts")
        let perl = "$SIG{INT} = sub { open(my $f, '>>', $ARGV[0]); print $f \"x\\n\"; close $f }; "
            + "open(my $r, '>', $ARGV[1]); close $r; select(undef, undef, undef, 0.05) while 1;"
        let terminal = TerminalRun()
        terminals.append(terminal)
        terminal.start(executable: try cli().path, arguments: ["exclusive", "--", "/usr/bin/perl", "-e", perl, counts.path, ready.path],
                       in: repo.folder)
        let up = await eventually { self.exists(ready) }
        XCTAssertTrue(up, "the command started: \(terminal.output)")

        terminal.type([0x03])

        let first = await eventually { (try? String(contentsOf: counts, encoding: .utf8))?.isEmpty == false }
        XCTAssertTrue(first, "the command got the interrupt: \(terminal.output)")
        try await Task.sleep(for: .milliseconds(700))
        let received = (try? String(contentsOf: counts, encoding: .utf8)) ?? ""
        XCTAssertEqual(received.components(separatedBy: "\n").filter { !$0.isEmpty }.count, 1, "one Ctrl-C, one SIGINT: \(received.debugDescription)")

        kill(terminal.pid, SIGTERM)
        let ended = await eventually { terminal.exitCode != nil }
        XCTAssertTrue(ended, "SIGTERM still goes on to the command, which ends it: \(terminal.output)")
    }

    /// A signal's handler can run in the middle of anything, another signal's handler and `malloc` with its lock
    /// held included. One that allocates then takes that lock twice, which ends linkc on the spot, and leaves its
    /// command running without the lock. Swift allocates where it does not show: on a thread's first checked access
    /// to a variable, among others.
    func testCatchingASignalAllocatesNothing() async throws {
        try skipWhereSignalsWait()
        let logger = try XCTUnwrap(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger"), "macOS no longer reports allocations")
            .assumingMemoryBound(to: MallocLogger?.self)
        let forwarder = SignalForwarder(for: [SIGUSR1])
        defer { forwarder.stop() }
        AllocationCount.thread.pointee = 0
        AllocationCount.count.pointee = 0
        logger.pointee = { _, _, _, _, _, _ in
            if UInt(bitPattern: pthread_self()) == AllocationCount.thread.pointee { AllocationCount.count.pointee += 1 }
        }
        defer { logger.pointee = nil }

        // Each signal comes on a thread of its own, where nothing of Swift's has run.
        func onANewThread(_ body: @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?) {
            var thread: pthread_t?
            XCTAssertEqual(pthread_create(&thread, nil, body, nil), 0)
            if let thread { pthread_join(thread, nil) }
        }
        onANewThread { _ in
            AllocationCount.thread.pointee = UInt(bitPattern: pthread_self())
            free(malloc(8))
            AllocationCount.thread.pointee = 0
            return nil
        }
        XCTAssertGreaterThan(AllocationCount.count.pointee, 0, "an allocation is seen")
        AllocationCount.count.pointee = 0
        onANewThread { _ in
            // A thread starts with the signals blocked that are for the one that made it, here every one.
            var usr1 = sigset_t()
            sigemptyset(&usr1)
            sigaddset(&usr1, SIGUSR1)
            pthread_sigmask(SIG_UNBLOCK, &usr1, nil)
            AllocationCount.thread.pointee = UInt(bitPattern: pthread_self())
            pthread_kill(pthread_self(), SIGUSR1)
            AllocationCount.thread.pointee = 0
            return nil
        }
        XCTAssertEqual(AllocationCount.count.pointee, 0)
        let caught = await eventually { forwarder.stopRequest == SIGUSR1 }
        XCTAssertTrue(caught, "the handler ran")
    }

    // MARK: Signals on a terminal of its own

    /// A process on a pseudo-terminal of its own, as a terminal app runs a shell or a command: it leads a new
    /// session whose controlling terminal is the pty, and closing the terminal is closing the master.
    private final class Pty: @unchecked Sendable {
        let pid: pid_t
        private let master: Int32
        private let lock = NSLock()
        private var text = Data()
        private var status: Int32?
        private let reader: DispatchSourceRead
        private let open = DispatchGroup()

        init(executable: String, arguments: [String], in folder: URL) throws {
            var size = winsize(ws_row: 24, ws_col: 80, ws_xpixel: 0, ws_ypixel: 0)
            let environment = ProcessInfo.processInfo.environment.map { "\($0.key)=\($0.value)" }
            // The test runner may have started with SIGHUP ignored, as a background job does, which every process
            // below it would keep: a terminal's process has the default dispositions and no signals blocked.
            let program = "use POSIX; $SIG{$_} = 'DEFAULT' for qw(HUP INT QUIT TERM); "
                + "POSIX::sigprocmask(SIG_SETMASK, POSIX::SigSet->new); exec { $ARGV[0] } @ARGV"
            let started = try XCTUnwrap(
                PseudoTerminalHelpers.fork(andExec: "/usr/bin/perl", args: ["perl", "-e", program, executable] + arguments, env: environment,
                                           currentDirectory: folder.path, desiredWindowSize: &size),
                "no pseudo-terminal could be opened")
            pid = started.pid
            master = started.masterFd
            reader = DispatchSource.makeReadSource(fileDescriptor: started.masterFd, queue: DispatchQueue(label: "exclusive-tests.pty"))
            open.enter()
            reader.setEventHandler { [unowned self] in
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = read(master, &buffer, buffer.count)
                if count > 0 { lock.withLock { text.append(contentsOf: buffer[..<count]) } } else { reader.cancel() }
            }
            let descriptor = started.masterFd
            let group = open
            reader.setCancelHandler {
                close(descriptor)
                group.leave()
            }
            reader.resume()
        }

        var output: String { lock.withLock { String(decoding: text, as: UTF8.self) } }

        /// What typing `bytes` at the terminal sends.
        func type(_ bytes: [UInt8]) {
            let written = bytes.withUnsafeBytes { write(master, $0.baseAddress, $0.count) }
            XCTAssertEqual(written, bytes.count, "typing at the terminal: \(String(cString: strerror(errno)))")
        }

        /// The terminal going away: the kernel hangs up its session.
        func closeTerminal() {
            reader.cancel()
            open.wait()
        }

        /// The process's exit status, 128 + the signal when one ended it; nil while it runs.
        func exitStatus(within seconds: TimeInterval = 15) async -> Int32? {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline {
                if let status = reap() { return status }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return reap()
        }

        private func reap() -> Int32? {
            lock.withLock {
                if status != nil { return status }
                var raw: Int32 = 0
                guard waitpid(pid, &raw, WNOHANG) == pid else { return nil }
                status = ExclusiveCommand.exitStatus(of: raw)
                return status
            }
        }

        /// Ends everything on the terminal: the process leads its group, and the command shares it.
        func end() {
            killpg(pid, SIGKILL)
            closeTerminal()
            var raw: Int32 = 0
            if lock.withLock({ status == nil }) { _ = waitpid(pid, &raw, 0) }
        }
    }

    private var ptys: [Pty] = []

    /// A command that counts the signals it is sent, one line each in `counts`, and says it is up by creating
    /// `ready`: both are in place before it is. With `endsOnHangup` it ends on a hangup, as most commands do.
    private func counter(in sandbox: URL, endsOnHangup: Bool = false) throws -> (arguments: [String], counts: URL, ready: URL) {
        let counts = sandbox.appendingPathComponent("counts")
        let ready = sandbox.appendingPathComponent("ready")
        let script = sandbox.appendingPathComponent("counter.pl")
        let program = """
            sub note { open(my $f, '>>', $ARGV[0]); print $f "$_[0]\\n"; close $f }
            $SIG{INT} = sub { note('int') };
            $SIG{HUP} = sub { note('hup'); exit 0 if $ARGV[2] };
            $SIG{TERM} = sub { note('term'); exit 0 };
            open(my $r, '>', $ARGV[1]); close $r;
            select(undef, undef, undef, 0.05) while 1;
            """
        try program.write(to: script, atomically: true, encoding: .utf8)
        return (["/usr/bin/perl", script.path, counts.path, ready.path, endsOnHangup ? "1" : ""], counts, ready)
    }

    private func signalsCounted(in counts: URL) -> [String] {
        ((try? String(contentsOf: counts, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func startOnTerminal(_ executable: String, _ arguments: [String], in folder: URL) throws -> Pty {
        let pty = try Pty(executable: executable, arguments: arguments, in: folder)
        ptys.append(pty)
        return pty
    }

    /// The terminal closes while a shell leads its session: the kernel hangs up the shell, which ends, and
    /// then the foreground group, linkc and the command, gets SIGHUP from the kernel. The command has its
    /// hangup from that; linkc passing its own copy on as well would give it two.
    func testAHangupWhenAShellLeadsTheSessionReachesTheCommandOnce() async throws {
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let command = try counter(in: sandbox)
        let line = ([try cli().path, "exclusive", "--"] + command.arguments).map { "\"\($0)\"" }.joined(separator: " ") + "; true"
        let terminal = try startOnTerminal("/bin/sh", ["-c", line], in: repo.folder)
        let up = await eventually { self.exists(command.ready) }
        XCTAssertTrue(up, "the command started: \(terminal.output)")

        terminal.closeTerminal()

        let first = await eventually { !self.signalsCounted(in: command.counts).isEmpty }
        XCTAssertTrue(first, "the command was hung up")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(signalsCounted(in: command.counts), ["hup"], "one hangup, one SIGHUP")
    }

    /// linkc leads the session itself (`ssh -t host linkc exclusive ...`, a tmux window, a terminal app that
    /// runs it directly): the kernel hangs up linkc alone, and the command only has linkc to hear it from.
    /// If the command did not get it, linkc would wait for it while holding the lock.
    func testAHangupWhenLinkcLeadsTheSessionReachesTheCommandAndFreesTheLock() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let command = try counter(in: sandbox, endsOnHangup: true)
        let terminal = try startOnTerminal(try cli().path, ["exclusive", "--"] + command.arguments, in: repo.folder)
        let up = await eventually { self.exists(command.ready) }
        XCTAssertTrue(up, "the command started: \(terminal.output)")

        terminal.closeTerminal()

        let ended = await terminal.exitStatus()
        XCTAssertEqual(ended, 0, "the command was hung up, ended, and linkc ended with its status")
        XCTAssertEqual(signalsCounted(in: command.counts), ["hup"])
        let next = try start(["--", "/usr/bin/true"], in: repo.folder)
        let status = await next.status(within: 15)
        XCTAssertEqual(status, 0, "the lock is free: \(next.stderr)")
    }

    /// An interrupt that comes as the terminal hangs up makes linkc ask a terminal that is going away. It must
    /// get an answer and not wait for the terminal, which would hold back every signal behind it, SIGTERM
    /// included.
    func testAnInterruptAsTheTerminalHangsUpDoesNotHoldBackTheSignalsAfterIt() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let command = try counter(in: repo.folder.deletingLastPathComponent())
        let terminal = try startOnTerminal(try cli().path, ["exclusive", "--"] + command.arguments, in: repo.folder)
        let up = await eventually { self.exists(command.ready) }
        XCTAssertTrue(up, "the command started: \(terminal.output)")

        kill(terminal.pid, SIGINT)
        terminal.closeTerminal()
        kill(terminal.pid, SIGTERM)

        let ended = await terminal.exitStatus()
        XCTAssertEqual(ended, 0, "SIGTERM after the interrupt reached the command, which ended: \(signalsCounted(in: command.counts))")
        XCTAssertTrue(signalsCounted(in: command.counts).contains("term"))
    }

    /// `kill -HUP` and `kill -TERM` sent to linkc are a process's own signals, not the terminal's, even when
    /// linkc is in the terminal's foreground group: the command has had nothing from the terminal.
    func testAHangupOrTerminateSentToLinkcInTheForegroundGroupReachesTheCommand() async throws {
        try skipWhereSignalsWait()
        for (signal, name) in [(SIGHUP, "hup"), (SIGTERM, "term")] {
            let repo = try makeRepository()
            let command = try counter(in: repo.folder.deletingLastPathComponent())
            let terminal = try startOnTerminal(try cli().path, ["exclusive", "--"] + command.arguments, in: repo.folder)
            let up = await eventually { self.exists(command.ready) }
            XCTAssertTrue(up, "the command started: \(terminal.output)")

            kill(terminal.pid, signal)

            let got = await eventually { !self.signalsCounted(in: command.counts).isEmpty }
            XCTAssertTrue(got, "the command got \(name): \(terminal.output)")
            try await Task.sleep(for: .milliseconds(400))
            XCTAssertEqual(signalsCounted(in: command.counts), [name], "signal \(signal) sent to linkc reaches the command once")
            terminal.end()
        }
    }

    /// A signal before the command is started means it is not started, whether it comes while linkc waits for
    /// the lock or in the moment after: the run stops, with the status a shell reports for it.
    func testASignalWhileWaitingForTheLockStopsTheRunBeforeTheCommandStarts() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let held = sandbox.appendingPathComponent("held")
        let holder = try start(shell("touch '\(held.path)'; while :; do sleep 0.05; done"), in: repo.folder)
        let holding = await eventually { self.exists(held) }
        XCTAssertTrue(holding, "the first run holds the lock: \(holder.stderr)")

        let cases: [(name: String, send: (Pty) -> Void, status: Int32)] = [
            ("Ctrl-C", { $0.type([0x03]) }, 130),
            ("Ctrl-backslash", { $0.type([0x1c]) }, 131),
            ("SIGTERM", { kill($0.pid, SIGTERM) }, 143),
            ("SIGHUP", { kill($0.pid, SIGHUP) }, 129),
        ]
        for current in cases {
            let command = try counter(in: sandbox)
            let terminal = try startOnTerminal(try cli().path, ["exclusive", "--"] + command.arguments, in: repo.folder)
            let waiting = await eventually { terminal.output.contains("waiting for") }
            XCTAssertTrue(waiting, "\(current.name): the second run waits: \(terminal.output)")

            current.send(terminal)

            let status = await terminal.exitStatus()
            XCTAssertEqual(status, current.status, "\(current.name): the run stopped: \(terminal.output)")
            XCTAssertTrue(terminal.output.contains("did not start"), "\(current.name) says why: \(terminal.output)")
            XCTAssertFalse(exists(command.ready), "\(current.name): the command never started")
            XCTAssertTrue(holder.process.isRunning, "\(current.name): the first run still holds the lock")
        }
    }

    /// A process left over from an earlier run keeps that run's token; the next holder has a new one.
    func testATokenLeftOverFromAnEarlierRunDoesNotBypassTheLock() async throws {
        try skipWhereSignalsWait()
        let repo = try makeRepository()
        let sandbox = repo.folder.deletingLastPathComponent()
        let variable = RepositoryLock.tokenVariable(forRoot: repo.root)
        let tokenFile = sandbox.appendingPathComponent("token")
        let earlier = try start(shell("printenv \(variable) > '\(tokenFile.path)'"), in: repo.folder)
        let earlierStatus = await earlier.status()
        XCTAssertEqual(earlierStatus, 0, earlier.stderr)
        let leftover = try String(contentsOf: tokenFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(leftover.isEmpty, "the earlier run's command was given its token")
        let started = sandbox.appendingPathComponent("started")
        let ran = sandbox.appendingPathComponent("ran")
        let holder = try start(shell("touch '\(started.path)'; exec sleep 120"), in: repo.folder)
        let held = await eventually { self.exists(started) }
        XCTAssertTrue(held, "the next holder started: \(holder.stderr)")

        let straggler = try start(shell("touch '\(ran.path)'"), in: repo.folder, environment: [variable: leftover])

        let said = await eventually { !straggler.stderr.isEmpty }
        XCTAssertTrue(said, "it waits and says so")
        XCTAssertTrue(straggler.stderr.hasPrefix("linkc exclusive: waiting for \(holder.pid) ("), straggler.stderr)
        XCTAssertFalse(exists(ran), "the old token let nothing through")
        kill(holder.pid, SIGTERM)
        let status = await straggler.status()
        XCTAssertEqual(status, 0, straggler.stderr)
        XCTAssertTrue(exists(ran))
    }

    /// A run in repository A that runs a command in B that runs one in A again: the last is still inside A's run.
    func testARunThroughAnotherRepositoryAndBackDoesNotWaitForItself() async throws {
        let a = try makeRepository()
        let b = try makeRepository()
        let sandbox = a.folder.deletingLastPathComponent()
        let cli = try cli().path
        let leaf = sandbox.appendingPathComponent("leaf.sh")
        let middle = sandbox.appendingPathComponent("middle.sh")
        try "cd '\(a.folder.path)' && exec '\(cli)' exclusive -- /bin/echo deep\n".write(to: leaf, atomically: true, encoding: .utf8)
        try "cd '\(b.folder.path)' && exec '\(cli)' exclusive -- /bin/sh '\(leaf.path)'\n".write(to: middle, atomically: true, encoding: .utf8)

        let run = try start(["--", "/bin/sh", middle.path], in: a.folder)

        let status = await run.status(within: 20)
        XCTAssertEqual(status, 0, "A, then B, then A again waits for no one: \(run.stderr)")
        XCTAssertEqual(run.stdout, "deep\n")
        XCTAssertEqual(run.stderr, "")
    }

    func testTheHelpSaysWhatAScrubbedEnvironmentDoes() {
        XCTAssertTrue(ExclusiveCommand.usage.contains("scrubbed environment"), ExclusiveCommand.usage)
        XCTAssertTrue(ExclusiveCommand.usage.contains("waits for the run it is part of"), ExclusiveCommand.usage)
    }
}

private typealias MallocLogger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

/// What one thread allocates, counted without allocating.
private enum AllocationCount {
    nonisolated(unsafe) static let thread = UnsafeMutablePointer<UInt>.allocate(capacity: 1)
    nonisolated(unsafe) static let count = UnsafeMutablePointer<Int>.allocate(capacity: 1)
}
