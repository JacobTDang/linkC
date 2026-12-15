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
        return ["--", "/bin/sh", "-c", "echo $$ > '\(pidFile.path)'; \(script)"]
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

    /// A terminal's Ctrl-C and hangup go to the whole foreground group, and the command shares linkc's
    /// group, so the terminal has already given it the signal: passing it on again would deliver it twice.
    func testASignalTheTerminalAlreadyGaveTheCommandIsNotPassedOnAgain() {
        for signal in [SIGINT, SIGHUP] {
            XCTAssertFalse(ExclusiveCommand.passesOn(signal, terminalGroup: 500, ownGroup: 500), "signal \(signal) in the foreground group")
        }
    }

    func testASignalIsPassedOnWhenTheTerminalDidNotGiveItToTheCommand() {
        for signal in [SIGINT, SIGHUP] {
            XCTAssertTrue(ExclusiveCommand.passesOn(signal, terminalGroup: 600, ownGroup: 500), "signal \(signal) in the background")
            XCTAssertTrue(ExclusiveCommand.passesOn(signal, terminalGroup: nil, ownGroup: 500), "signal \(signal) with no terminal")
        }
    }

    func testTerminateIsAlwaysPassedOn() {
        XCTAssertTrue(ExclusiveCommand.passesOn(SIGTERM, terminalGroup: 500, ownGroup: 500), "a terminal never sends it")
        XCTAssertTrue(ExclusiveCommand.passesOn(SIGTERM, terminalGroup: nil, ownGroup: 500))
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

    /// A process left over from an earlier run keeps that run's token; the next holder has a new one.
    func testATokenLeftOverFromAnEarlierRunDoesNotBypassTheLock() async throws {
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
