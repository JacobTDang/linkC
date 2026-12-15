import XCTest
@testable import LinkCKit

@MainActor
final class SharedBrowserTests: XCTestCase {
    nonisolated(unsafe) private var root: URL!
    private var launcher: FakeBrowserLauncher!
    private var devTools: FakeDevTools!
    private var processes: FakeProcesses!
    private var clock: SteppingClock!
    private var notices: [String] = []
    private var changes: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-shared-browser-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: agentBrowserHome, withIntermediateDirectories: true)
        launcher = FakeBrowserLauncher()
        devTools = FakeDevTools()
        processes = FakeProcesses()
        clock = SteppingClock()
        notices = []
        changes = []
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
        try await super.tearDown()
    }

    private var support: URL { root.appendingPathComponent("support") }
    private var agentBrowserHome: URL { root.appendingPathComponent("agent-browser-home") }
    private var files: BrowserFiles { BrowserFiles(directory: root.appendingPathComponent("browsers")) }

    private func makeBrowser() -> SharedBrowser {
        let browser = SharedBrowser(
            applicationSupport: support, agentBrowserHome: agentBrowserHome, files: files,
            chromePath: "/Applications/Google Chrome",
            launcher: launcher, devTools: devTools, processes: processes,
            now: { [clock] in clock!.now() },
            sleep: { [clock] in try await clock!.sleep($0) },
            report: { [weak self] in self?.notices.append($0) })
        browser.onChange = { [weak self] in self?.changes.append($0) }
        return browser
    }

    /// agent-browser's own record of the tab session `sessionId`'s server is pinned to.
    private func pin(_ sessionId: String, to target: String) throws {
        try Data(#"{"targetId":"\#(target)","url":"","pinned":true}"#.utf8)
            .write(to: agentBrowserHome.appendingPathComponent("linkc-\(sessionId).target"))
    }

    private func targetFileExists(_ sessionId: String) -> Bool {
        FileManager.default.fileExists(atPath: agentBrowserHome.appendingPathComponent("linkc-\(sessionId).target").path)
    }

    /// The `index`th Chrome launched, if there was one.
    private func chrome(_ index: Int) -> FakeBrowserProcess? {
        launcher.processes.indices.contains(index) ? launcher.processes[index] : nil
    }

    private func startError(_ browser: SharedBrowser, _ root: String = "/tmp/project") async -> String? {
        do {
            _ = try await browser.start(repository: root)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    // MARK: - Starting and stopping

    func testStartingRunsOneHeadlessChromeAndWritesTheBrowserFile() async throws {
        let browser = makeBrowser()

        let port = try await browser.start(repository: "/tmp/project")

        XCTAssertEqual(port, 43117)
        XCTAssertEqual(browser.port(of: "/tmp/project"), 43117)
        XCTAssertEqual(try files.read(root: "/tmp/project"), BrowserFile(root: "/tmp/project", port: 43117))
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertTrue(launcher.launches[0].contains("--remote-debugging-port=0"))
        XCTAssertTrue(launcher.launches[0].contains("--headless=new"))
        XCTAssertEqual(changes, ["/tmp/project", "/tmp/project"], "starting, then running")
    }

    /// Two starts at once, while Chrome is still starting, share the one it starts.
    func testTwoStartsAtOnceStartOneChrome() async throws {
        launcher.publishesPort = nil
        var sleeps = 0
        clock.onSleep = { [launcher] in
            sleeps += 1
            if sleeps == 5 { launcher!.publish(port: 43117) }
        }
        let browser = makeBrowser()

        async let first = browser.start(repository: "/tmp/project")
        async let second = browser.start(repository: "/tmp/project")
        let ports = try await [first, second]

        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertEqual(ports, [43117, 43117])
    }

    func testEachRepositoryHasItsOwnChromeAndFile() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/a")
        launcher.publishesPort = 50001
        _ = try await browser.start(repository: "/tmp/b")

        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertEqual(try files.read(root: "/tmp/a")?.port, 43117)
        XCTAssertEqual(try files.read(root: "/tmp/b")?.port, 50001)
    }

    func testStoppingStopsChromeAndRemovesTheBrowserFile() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")

        browser.stop(repository: "/tmp/project")

        XCTAssertEqual(chrome(0)?.isRunning, false)
        XCTAssertNil(try files.read(root: "/tmp/project"))
        XCTAssertNil(browser.port(of: "/tmp/project"))
        XCTAssertTrue(notices.isEmpty, "a stop is not a crash: \(notices)")
        XCTAssertEqual(launcher.launches.count, 1, "and is not restarted")
    }

    /// A browser closed while its Chrome starts leaves nothing running and no file.
    func testStoppingWhileChromeStartsLeavesNothingRunning() async throws {
        launcher.publishesPort = nil
        let browser = makeBrowser()
        clock.onSleep = { [launcher] in
            browser.stop(repository: "/tmp/project")
            launcher!.publish(port: 43117)
        }

        let error = await startError(browser)

        XCTAssertNotNil(error)
        XCTAssertEqual(chrome(0)?.isRunning, false)
        XCTAssertNil(try files.read(root: "/tmp/project"))
        XCTAssertNil(browser.port(of: "/tmp/project"))
    }

    func testRepositoryRootIsTheCommonGitFoldersParentForWorktreesAndSubfolders() async throws {
        let repo = root.appendingPathComponent("repo")
        let worktree = root.appendingPathComponent("wt")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let git = try XCTUnwrap(GitClient.resolveGit())
        for args in [["init", "-q"], ["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "x"],
                     ["worktree", "add", "-q", worktree.path]] {
            let result = try LiveProcessRunner.runCapturingSync(executable: git, args: ["-C", repo.path] + args, cwd: nil, timeout: 20)
            XCTAssertEqual(result.status, 0, result.stderr)
        }
        let plain = root.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: plain, withIntermediateDirectories: true)
        let runner = LiveProcessRunner()

        let expected = ProjectPath.canonical(repo.path)
        let fromRepo = try await SharedBrowser.repositoryRoot(of: repo.path, runner: runner, git: git)
        let fromWorktree = try await SharedBrowser.repositoryRoot(of: worktree.path, runner: runner, git: git)
        let fromSub = try await SharedBrowser.repositoryRoot(of: repo.appendingPathComponent("sub").path, runner: runner, git: git)
        let fromPlain = try await SharedBrowser.repositoryRoot(of: plain.path, runner: runner, git: git)
        XCTAssertEqual(fromRepo, expected)
        XCTAssertEqual(fromWorktree, expected)
        XCTAssertEqual(fromSub, expected)
        XCTAssertEqual(fromPlain, ProjectPath.canonical(plain.path))
    }

    func testSessionNamesMapToLinkCSessions() {
        XCTAssertEqual(SharedBrowser.sessionName(for: "S-1"), "linkc-S-1")
        XCTAssertEqual(SharedBrowser.sessionId(fromSessionName: "linkc-S-1"), "S-1")
        XCTAssertNil(SharedBrowser.sessionId(fromSessionName: "linkc-"))
        XCTAssertNil(SharedBrowser.sessionId(fromSessionName: "default"))
    }

    /// At launch, a browser file whose port does not answer (linkC quit without removing it, or crashed) goes.
    func testPruningRemovesTheFilesOfBrowsersThatDoNotAnswer() async throws {
        try files.write(BrowserFile(root: "/tmp/dead", port: 1111))
        try files.write(BrowserFile(root: "/tmp/live", port: 2222))
        devTools.answeringPorts = [2222]
        let browser = makeBrowser()

        await browser.pruneStaleFiles().value

        XCTAssertNil(try files.read(root: "/tmp/dead"))
        XCTAssertNotNil(try files.read(root: "/tmp/live"))
    }

    /// The launch-time prune checks a stale file's port while a start writes a new file for the same
    /// repository, here on the same port: the start waits for the prune, so the new file stays.
    func testAStartWaitsForThePruneSoItsFileIsNotRemoved() async throws {
        try files.write(BrowserFile(root: "/tmp/project", port: 43117))
        let reached = TestGate(), release = TestGate()
        devTools.onAnswers = {
            await reached.open()
            await release.wait()
        }
        let browser = makeBrowser()
        let pruning = browser.pruneStaleFiles()
        await reached.wait()

        let starting = Task { try await browser.start(repository: "/tmp/project") }
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(launcher.launches.count, 0, "no Chrome starts while the prune runs")
        await release.open()
        await pruning.value
        _ = try await starting.value

        XCTAssertEqual(try files.read(root: "/tmp/project")?.port, 43117)
    }

    /// The Browser tab closes right after launch, while the launch-time prune still runs: the start that
    /// waits for the prune finds no instance for `stop` to cancel, so it must not launch Chrome, or
    /// write a browser file, for a Browser that is gone.
    func testAStopWhileAStartWaitsForThePruneLaunchesNothing() async throws {
        try files.write(BrowserFile(root: "/tmp/dead", port: 1111))
        let reached = TestGate(), release = TestGate()
        devTools.onAnswers = {
            await reached.open()
            await release.wait()
        }
        let browser = makeBrowser()
        let pruning = browser.pruneStaleFiles()
        await reached.wait()
        let starting = Task { await self.startError(browser) }
        for _ in 0..<50 { await Task.yield() }

        browser.stop(repository: "/tmp/project")
        await release.open()
        await pruning.value
        let error = await starting.value

        XCTAssertEqual(launcher.launches.count, 0, "no Chrome starts for a Browser that was closed")
        XCTAssertNil(try files.read(root: "/tmp/project"))
        XCTAssertNil(browser.state(of: "/tmp/project"))
        XCTAssertTrue(error?.contains("stopped while it started") == true, error ?? "the start did not fail")
    }

    /// Quitting while a start waits for the prune: nothing may run after linkC quits, so the start
    /// launches no Chrome, writes no browser file, and says why.
    func testQuittingWhileAStartWaitsForThePruneLaunchesNothing() async throws {
        try files.write(BrowserFile(root: "/tmp/dead", port: 1111))
        let reached = TestGate(), release = TestGate()
        devTools.onAnswers = {
            await reached.open()
            await release.wait()
        }
        let browser = makeBrowser()
        let pruning = browser.pruneStaleFiles()
        await reached.wait()
        let starting = Task { await self.startError(browser) }
        for _ in 0..<50 { await Task.yield() }

        browser.stopAll()
        await release.open()
        await pruning.value
        let error = await starting.value

        XCTAssertEqual(launcher.launches.count, 0, "no Chrome starts while linkC quits")
        XCTAssertNil(try files.read(root: "/tmp/project"))
        XCTAssertTrue(error?.contains("linkC is quitting") == true, error ?? "the start did not fail")
    }

    /// A stop that came before a later start is not that start's: closing a Browser and adding it again
    /// while the prune runs starts the new one.
    func testAStartAskedAfterAStopWhileThePruneRunsStillLaunches() async throws {
        try files.write(BrowserFile(root: "/tmp/dead", port: 1111))
        let reached = TestGate(), release = TestGate()
        devTools.onAnswers = {
            await reached.open()
            await release.wait()
        }
        let browser = makeBrowser()
        let pruning = browser.pruneStaleFiles()
        await reached.wait()
        browser.stop(repository: "/tmp/project")
        let starting = Task { await self.startError(browser) }
        for _ in 0..<50 { await Task.yield() }

        await release.open()
        await pruning.value
        let error = await starting.value

        XCTAssertNil(error)
        XCTAssertEqual(launcher.launches.count, 1)
        XCTAssertEqual(try files.read(root: "/tmp/project")?.port, 43117)
    }

    /// The Browser tab's socket comes through the browser's own DevTools client, not a new one each time.
    func testTheBrowserSocketIsAskedOfTheBrowsersOwnDevToolsClient() async throws {
        let browser = makeBrowser()

        let socket = try await browser.browserSocket(port: 43117)

        XCTAssertEqual(socket.absoluteString, "ws://127.0.0.1:43117/devtools/browser/x")
        XCTAssertEqual(devTools.socketRequests, [43117])
    }

    // MARK: - Starts that fail

    /// The port file a dead Chrome left behind names a port nobody listens on; it is removed before
    /// the launch, so only the new Chrome's port is read.
    func testAStalePortFileIsNotReadAsTheNewChromesPort() async throws {
        let profile = SharedBrowser.profileDirectory(for: "/tmp/project", in: support)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try Data("1111\n/devtools/browser/old\n".utf8).write(to: profile.appendingPathComponent("DevToolsActivePort"))
        launcher.publishesPort = nil
        clock.onSleep = { [launcher] in launcher!.publish(port: 43117) }
        let browser = makeBrowser()

        let port = try await browser.start(repository: "/tmp/project")

        XCTAssertEqual(port, 43117)
    }

    func testAChromeThatNeverPublishesAPortIsStoppedAndSaysSo() async throws {
        launcher.publishesPort = nil
        let browser = makeBrowser()

        let error = await startError(browser)

        XCTAssertTrue(error?.contains("DevTools port") == true, error ?? "no error")
        XCTAssertEqual(chrome(0)?.isRunning, false)
        XCTAssertNil(try files.read(root: "/tmp/project"))
    }

    func testAChromeThatExitsAtOnceSaysWhatItPrinted() async throws {
        launcher.publishesPort = nil
        clock.onSleep = { [launcher, support] in
            guard let process = launcher!.processes.last, process.isRunning else { return }
            let log = SharedBrowser.logFile(for: "/tmp/project", in: support)
            try? Data("noise\nFailed to create SingletonLock: File exists (17)\n\n".utf8).write(to: log)
            process.exit(status: 21)
        }
        let browser = makeBrowser()

        let error = await startError(browser)

        XCTAssertTrue(error?.contains("Failed to create SingletonLock: File exists (17)") == true, error ?? "no error")
    }

    func testAMissingChromeSaysSoAndLaunchesNothing() async throws {
        launcher.available = false
        let browser = makeBrowser()

        let error = await startError(browser)

        XCTAssertTrue(error?.contains("Google Chrome is not installed") == true, error ?? "no error")
        XCTAssertTrue(launcher.launches.isEmpty)
    }

    /// A linkC that crashed left its Chrome running, reparented to launchd and holding the profile's
    /// lock; a new Chrome on that profile would abort. That leftover is stopped first.
    func testALeftoverChromeOfACrashedLinkCIsStoppedBeforeTheLaunch() async throws {
        let profile = SharedBrowser.profileDirectory(for: "/tmp/project", in: support)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: profile.appendingPathComponent("SingletonLock").path,
                                                   withDestinationPath: "MyMac-777")
        try Data("5555\n/devtools/browser/old\n".utf8).write(to: profile.appendingPathComponent("DevToolsActivePort"))
        processes.add(pid: 777, arguments: ["/Applications/Google Chrome", "--user-data-dir=\(profile.path)"], parent: 1)
        let events = LockedBox<[String]>([])
        processes.events = { events.value.append($0) }
        launcher.events = { events.value.append($0) }
        let browser = makeBrowser()

        let port = try await browser.start(repository: "/tmp/project")

        XCTAssertEqual(processes.signals.map(\.pid), [777])
        XCTAssertEqual(events.value, ["signal \(SIGTERM)", "launch"], "the leftover is stopped before the launch")
        XCTAssertEqual(port, 43117, "the leftover's port file is not the new Chrome's")
    }

    func testAChromeOfALiveProcessHoldingTheProfileIsLeftAloneAndReported() async throws {
        let profile = SharedBrowser.profileDirectory(for: "/tmp/project", in: support)
        try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: profile.appendingPathComponent("SingletonLock").path,
                                                   withDestinationPath: "MyMac-777")
        processes.add(pid: 777, arguments: ["/Applications/Google Chrome", "--user-data-dir=\(profile.path)"], parent: 4242)
        let browser = makeBrowser()

        let error = await startError(browser)

        XCTAssertTrue(processes.signals.isEmpty)
        XCTAssertTrue(launcher.launches.isEmpty)
        XCTAssertTrue(error?.contains("777") == true, error ?? "no error")
    }

    /// A lock naming a pid that is no longer this profile's Chrome is not acted on: another program
    /// that took the pid, or a Chrome on another profile, even one launchd adopted.
    func testALockWhosePidIsNoLongerThisProfilesChromeKillsNothing() async throws {
        let other = SharedBrowser.profileDirectory(for: "/tmp/other", in: support)
        processes.add(pid: 777, arguments: ["/usr/bin/vim"], parent: 1)
        processes.add(pid: 888, arguments: ["/Applications/Google Chrome", "--user-data-dir=\(other.path)"], parent: 1)
        let browser = makeBrowser()

        for (project, pid) in [("/tmp/project", 777), ("/tmp/project2", 888)] {
            let profile = SharedBrowser.profileDirectory(for: project, in: support)
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(atPath: profile.appendingPathComponent("SingletonLock").path,
                                                       withDestinationPath: "MyMac-\(pid)")
            let error = await startError(browser, project)
            XCTAssertNil(error, project)
        }

        XCTAssertTrue(processes.signals.isEmpty, "\(processes.signals)")
        XCTAssertEqual(launcher.launches.count, 2)
    }

    // MARK: - A Chrome still stopping

    /// A browser closed and added again at once finds the old Chrome still holding the profile's lock,
    /// as linkC's own child: the start waits for it to exit.
    func testAStartRightAfterAStopWaitsForTheStoppingChrome() async throws {
        launcher.holdsLock = processes
        launcher.ignoresStop = true
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        browser.stop(repository: "/tmp/project")
        XCTAssertEqual(chrome(0)?.isRunning, true, "told to stop; nothing waited")
        var sleeps = 0
        clock.onSleep = { [launcher] in
            sleeps += 1
            if sleeps == 3 { launcher!.processes[0].exit(status: 0) }
        }

        let port = try await browser.start(repository: "/tmp/project")

        XCTAssertEqual(port, 43117)
        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertEqual(chrome(0)?.killCount, 0, "it exited in time")
        XCTAssertTrue(notices.isEmpty, notices.joined(separator: "\n"))
    }

    /// One that has not exited five seconds later is killed, and the start goes on.
    func testAStoppingChromeThatDoesNotExitIsKilledAfterFiveSeconds() async throws {
        launcher.holdsLock = processes
        launcher.ignoresStop = true
        var events: [String] = []
        var killedAt: Date?
        launcher.events = { [clock] in
            events.append($0)
            if $0.hasPrefix("kill") { killedAt = clock!.time }
        }
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        browser.stop(repository: "/tmp/project")
        let stoppedAt = clock.time

        let port = try await browser.start(repository: "/tmp/project")

        XCTAssertEqual(port, 43117)
        XCTAssertEqual(events, ["launch", "stop 1001", "kill 1001", "launch"])
        XCTAssertEqual(try XCTUnwrap(killedAt).timeIntervalSince(stoppedAt), SharedBrowser.stopTimeout, accuracy: 0.1)
    }

    // MARK: - Chrome dying

    /// A Chrome that dies starts again at once on the same port, so the browser file stays right and
    /// the agents' next call reaches it.
    func testAChromeThatDiesStartsAgainOnItsPortAndKeepsItsFile() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        launcher.publishesPort = 50001

        chrome(0)?.exit(status: 9)
        await browser.settle()

        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertTrue(launcher.launches[1].contains("--remote-debugging-port=43117"), "\(launcher.launches)")
        XCTAssertEqual(browser.port(of: "/tmp/project"), 43117)
        XCTAssertEqual(try files.read(root: "/tmp/project")?.port, 43117)
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("started it again on the same port"), notices[0])
    }

    /// When another program holds the port, Chrome says so at once; the file goes and the user is told.
    func testARestartThatCannotHaveItsPortRemovesTheFileAndSaysSo() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        launcher.takenPorts = [43117]

        chrome(0)?.exit(status: 9)
        await browser.settle()

        XCTAssertEqual(chrome(1)?.isRunning, false)
        XCTAssertNil(try files.read(root: "/tmp/project"))
        XCTAssertNil(browser.port(of: "/tmp/project"))
        XCTAssertEqual(notices.count, 1)
        XCTAssertTrue(notices[0].contains("Another program holds port 43117"), notices[0])
    }

    /// A Chrome that dies again within a minute of its restart is left down, and its file goes.
    func testAChromeThatDiesAgainSoonAfterItsRestartIsLeftDown() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        chrome(0)?.exit(status: 9)
        await browser.settle()

        chrome(1)?.exit(status: 9)
        await browser.settle()

        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertNil(try files.read(root: "/tmp/project"))
        XCTAssertTrue(notices.last?.contains("stopped again") == true, notices.last ?? "none")
    }

    // MARK: - State, as the Browser tab shows it

    /// The Browser pane shows its repository's Chrome; before the repository is known it is starting,
    /// unless finding the repository failed, which it shows instead of starting forever.
    func testThePaneShowsWhyItsRepositoryCouldNotBeFound() {
        XCTAssertEqual(BrowserState.shown(root: "/r", status: .running(port: 1), rootFailure: nil, asked: true), .running(port: 1))
        XCTAssertEqual(BrowserState.shown(root: "/r", status: .failed("gone"), rootFailure: nil, asked: true), .failed("gone"))
        XCTAssertEqual(BrowserState.shown(root: nil, status: nil, rootFailure: nil, asked: false), .starting)
        XCTAssertEqual(BrowserState.shown(root: nil, status: nil, rootFailure: "not a repository", asked: false), .failed("not a repository"))
        XCTAssertEqual(BrowserState.shown(root: "/r", status: nil, rootFailure: nil, asked: true), .starting)
    }

    /// A repository nothing was asked to start has no Chrome coming: the pane says so, with `reconnect`,
    /// instead of "starting" for good.
    func testThePaneIsNeverStartingForARepositoryNothingAskedToStart() {
        guard case .failed(let reason) = BrowserState.shown(root: "/r", status: nil, rootFailure: nil, asked: false) else {
            return XCTFail("a repository nothing asked to start must not show as starting")
        }
        XCTAssertTrue(reason.contains("/r"), reason)
        XCTAssertEqual(BrowserState.shown(root: "/r", status: .running(port: 1), rootFailure: nil, asked: false), .running(port: 1))
    }

    /// `+ → Browser` before the repository is found, then the repository is found by the project coming
    /// on screen again: the add is finished there, not left for the `+` that failed.
    func testFindingTheRepositoryOfAProjectBeingAddedFinishesTheAdd() {
        XCTAssertEqual(BrowserRootStep.afterRootFound(adding: true, added: false, hasState: false), .finishAdd)
        XCTAssertEqual(BrowserRootStep.afterRootFound(adding: true, added: true, hasState: true), .finishAdd)
    }

    func testFindingTheRepositoryOfAnAddedBrowserWithNoChromeStartsIt() {
        XCTAssertEqual(BrowserRootStep.afterRootFound(adding: false, added: true, hasState: false), .start)
    }

    func testFindingTheRepositoryOfAnythingElseDoesNothing() {
        XCTAssertEqual(BrowserRootStep.afterRootFound(adding: false, added: false, hasState: false), .nothing, "never added, or closed meanwhile")
        XCTAssertEqual(BrowserRootStep.afterRootFound(adding: false, added: true, hasState: true), .nothing, "already starting or started")
        XCTAssertEqual(BrowserRootStep.afterRootFound(adding: false, added: false, hasState: true), .nothing)
    }

    /// A Chrome that died and could not start again is not left "starting": it failed, saying why.
    func testARestartThatFailsLeavesTheStateFailedWithItsReason() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        XCTAssertEqual(browser.state(of: "/tmp/project"), .running(port: 43117))
        launcher.takenPorts = [43117]

        chrome(0)?.exit(status: 9)
        await browser.settle()

        guard case .failed(let reason)? = browser.state(of: "/tmp/project") else {
            return XCTFail("expected failed, got \(String(describing: browser.state(of: "/tmp/project")))")
        }
        XCTAssertTrue(reason.contains("Another program holds port 43117"), reason)
    }

    /// One that kept dying is left down, and says so.
    func testAChromeLeftDownIsFailedSayingItStoppedAgain() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        chrome(0)?.exit(status: 9)
        await browser.settle()

        chrome(1)?.exit(status: 9)
        await browser.settle()

        guard case .failed(let reason)? = browser.state(of: "/tmp/project") else {
            return XCTFail("expected failed, got \(String(describing: browser.state(of: "/tmp/project")))")
        }
        XCTAssertTrue(reason.contains("stopped again"), reason)
    }

    /// While a restart runs the state is starting; a new start forgets the old failure, and a stop
    /// the user asked for is no state at all.
    func testTheStateIsStartingDuringARestartAndNoneAfterAStop() async throws {
        let browser = makeBrowser()
        XCTAssertNil(browser.state(of: "/tmp/project"))
        _ = try await browser.start(repository: "/tmp/project")
        launcher.takenPorts = [43117]
        chrome(0)?.exit(status: 9)
        XCTAssertEqual(browser.state(of: "/tmp/project"), .starting)
        await browser.settle()

        launcher.takenPorts = []
        _ = try await browser.start(repository: "/tmp/project")
        XCTAssertEqual(browser.state(of: "/tmp/project"), .running(port: 43117))

        browser.stop(repository: "/tmp/project")
        XCTAssertNil(browser.state(of: "/tmp/project"))
    }

    /// Even when the exit was not reported yet, a Chrome that is not running is not handed out.
    func testAChromeThatIsNotRunningIsNeverHandedOut() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        chrome(0)?.isRunning = false

        let port = try await browser.start(repository: "/tmp/project")

        XCTAssertEqual(launcher.launches.count, 2)
        XCTAssertEqual(port, 43117, "started again on the port agents have")
        XCTAssertEqual(chrome(1)?.isRunning, true)
    }

    // MARK: - Sessions' tabs

    /// Every tab the session was seen pinned to is closed when it ends — `tab_new` moves the pin —
    /// and only those; its pinned tab is forgotten. Chrome stays: the user added it.
    func testEndingASessionClosesEveryTabItWasPinnedToAndForgetsItsTab() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1", "U1"]
        try pin("S1", to: "T1")
        try pin("S2", to: "U1")
        await browser.trackTabs(sessions: ["S1", "S2"])
        devTools.pages += ["T2"]
        try pin("S1", to: "T2")
        await browser.trackTabs(sessions: ["S1", "S2"])

        browser.sessionEnded("S1")
        await browser.settle()

        XCTAssertEqual(devTools.closed.sorted(), ["T1", "T2", "boot"])
        XCTAssertFalse(targetFileExists("S1"))
        XCTAssertTrue(targetFileExists("S2"))
        XCTAssertEqual(chrome(0)?.stopCount, 0)
        XCTAssertTrue(notices.isEmpty, notices.joined(separator: "\n"))
    }

    /// A tab nobody is pinned to (a popup, or `tab_new` then a switch back) belongs to the session
    /// when it is the only one using that browser.
    func testANewTabNobodyPinnedIsTheOnlySessionsTab() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1", "P1"]
        try pin("S1", to: "T1")
        await browser.trackTabs(sessions: ["S1", "S2"])

        browser.sessionEnded("S1")
        await browser.settle()

        XCTAssertEqual(devTools.closed.sorted(), ["P1", "T1", "boot"])
    }

    /// A tab no linkC session can own — opened while none used the browser — is left alone.
    func testATabWhileNoSessionUsesTheBrowserHasNoOwner() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["X1"]
        await browser.trackTabs(sessions: ["S1"])

        XCTAssertEqual(browser.owners(in: "/tmp/project"), [:])
        browser.sessionEnded("S1")
        await browser.settle()
        XCTAssertTrue(devTools.closed.isEmpty)
    }

    /// A tab a session was pinned to and left between two looks is never seen pinned. It may be any
    /// of that browser's sessions', so it closes once the last of them ends.
    func testATabPinnedAndLeftBetweenTwoLooksClosesWhenTheSessionsThatMayOwnItEnd() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1", "U1"]
        try pin("S1", to: "T1")
        try pin("S2", to: "U1")
        await browser.trackTabs(sessions: ["S1", "S2"])
        devTools.pages += ["T2", "T3"]
        try pin("S1", to: "T3")
        await browser.trackTabs(sessions: ["S1", "S2"])

        browser.sessionEnded("S1")
        await browser.settle()
        XCTAssertEqual(devTools.closed.sorted(), ["T1", "T3", "boot"], "T2 may still be S2's")

        browser.sessionEnded("S2")
        await browser.settle()
        XCTAssertEqual(devTools.closed.sorted(), ["T1", "T2", "T3", "U1", "boot"])
    }

    /// A session's end never closes the tab another session is pinned to now, though it was the
    /// ending session's: the other session moved onto it and is using it.
    func testASessionsEndLeavesATabAnotherSessionIsPinnedToNow() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1", "U1"]
        try pin("S1", to: "T1")
        try pin("S2", to: "U1")
        await browser.trackTabs(sessions: ["S1", "S2"])
        try pin("S2", to: "T1")

        browser.sessionEnded("S1")
        await browser.settle()

        XCTAssertFalse(devTools.closed.contains("T1"), "S2 is pinned to it now: \(devTools.closed)")
    }

    /// A popup belongs to the session whose tab opened it, however many share the browser, and so
    /// does a popup of that popup.
    func testAPopupClosesWithTheSessionWhoseTabOpenedIt() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1", "U1"]
        try pin("S1", to: "T1")
        try pin("S2", to: "U1")
        await browser.trackTabs(sessions: ["S1", "S2"])
        devTools.pages += ["P2", "P1", "Q1"]
        devTools.openers = ["P1": "T1", "P2": "P1", "Q1": "U1"]
        await browser.trackTabs(sessions: ["S1", "S2"])

        XCTAssertEqual(browser.owners(in: "/tmp/project")["P2"], ["S1"])
        XCTAssertEqual(browser.sessionsUsing("/tmp/project"), ["S1", "S2"])
        browser.sessionEnded("S1")
        await browser.settle()

        XCTAssertEqual(devTools.closed.sorted(), ["P1", "P2", "T1", "boot"])
        XCTAssertEqual(browser.sessionsUsing("/tmp/project"), ["S2"])
    }

    // MARK: - Chrome's initial blank page

    /// Chrome opens on a blank page, not its own new-tab page: with the new-tab page, the first pinned
    /// attach added one more blank tab.
    func testChromeOpensOnABlankPageNotItsNewTabPage() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        XCTAssertEqual(launcher.launches.first?.last, "about:blank")
    }

    func testTheInitialBlankPageClosesOnceASessionHasItsOwnTab() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1"]
        try pin("S1", to: "T1")

        await browser.trackTabs(sessions: ["S1"])
        await browser.trackTabs(sessions: ["S1"])

        XCTAssertEqual(devTools.closed, ["boot"])
    }

    func testTheInitialBlankPageStaysOpenUntilASessionHasItsOwnTab() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")

        await browser.trackTabs(sessions: ["S1"])

        XCTAssertTrue(devTools.closed.isEmpty)
    }

    /// Being pinned there makes it that session's page.
    func testTheInitialBlankPagePinnedByASessionStaysOpen() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1"]
        try pin("S1", to: "boot")
        try pin("S2", to: "T1")

        await browser.trackTabs(sessions: ["S1", "S2"])

        XCTAssertTrue(devTools.closed.isEmpty)
    }

    /// Stale target files from a dead Chrome cannot close the replacement Chrome's only page.
    func testTheInitialBlankPageSurvivesStalePinsAfterAChromeRestart() async throws {
        let browser = makeBrowser()
        devTools.pages = ["old-boot"]
        _ = try await browser.start(repository: "/tmp/project")
        try pin("S1", to: "dead-tab")
        devTools.pages = ["new-boot"]

        chrome(0)?.exit(status: 9)
        await browser.settle()
        await browser.trackTabs(sessions: ["S1"])

        XCTAssertTrue(devTools.closed.isEmpty)
    }

    /// A failed blank close is reported once, is not retried, and does not consume tab-close's notice.
    func testTheInitialBlankCloseFailureIsReportedOnceAndNotRetried() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1", "T2"]
        try pin("S1", to: "T1")
        try pin("S2", to: "T2")
        devTools.closeError = CocoaError(.fileWriteUnknown)

        await browser.trackTabs(sessions: ["S1", "S2"])
        await browser.trackTabs(sessions: ["S1", "S2"])
        browser.sessionEnded("S1")
        await browser.settle()

        XCTAssertEqual(devTools.closeAttempts.filter { $0 == "boot" }.count, 1)
        XCTAssertEqual(notices.count, 2, notices.joined(separator: "\n"))
    }

    /// Stopping during the blank close cannot bring the stopped Chrome back.
    func testTheInitialBlankCloseDoesNotRestoreABrowserStoppedWhileItWaits() async throws {
        let browser = makeBrowser()
        devTools.pages = ["boot"]
        _ = try await browser.start(repository: "/tmp/project")
        devTools.pages += ["T1"]
        try pin("S1", to: "T1")
        devTools.onClose = { @MainActor in browser.stop(repository: "/tmp/project") }

        await browser.trackTabs(sessions: ["S1"])

        XCTAssertNil(browser.port(of: "/tmp/project"))
        XCTAssertEqual(chrome(0)?.isRunning, false)
    }

    // MARK: - Quitting

    func testQuittingStopsEveryChromeAndRemovesEveryFile() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        launcher.publishesPort = 50001
        _ = try await browser.start(repository: "/tmp/other")

        browser.stopAll()

        XCTAssertEqual(launcher.processes.map(\.isRunning), [false, false])
        XCTAssertNil(try files.read(root: "/tmp/project"))
        XCTAssertNil(try files.read(root: "/tmp/other"))
    }

    /// Nothing runs after linkC quits, so a Chrome still starting is stopped before `stopAll` returns.
    func testQuittingWhileAChromeStartsStopsItAtOnce() async throws {
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/running")
        launcher.publishesPort = nil
        var runningAfterQuit: [Bool]?
        clock.onSleep = { [launcher] in
            guard runningAfterQuit == nil, launcher!.processes.count == 2 else { return }
            browser.stopAll()
            runningAfterQuit = launcher!.processes.map(\.isRunning)
        }

        let error = await startError(browser)

        XCTAssertEqual(runningAfterQuit, [false, false])
        XCTAssertNotNil(error)
        XCTAssertEqual(launcher.launches.count, 2)
    }

    /// A Chrome told to stop that has not exited is killed at quit.
    func testQuittingKillsAChromeThatHasNotStoppedYet() async throws {
        launcher.ignoresStop = true
        let browser = makeBrowser()
        _ = try await browser.start(repository: "/tmp/project")
        browser.stop(repository: "/tmp/project")

        browser.stopAll()

        XCTAssertEqual(chrome(0)?.killCount, 1)
        XCTAssertEqual(chrome(0)?.isRunning, false)
    }
}

/// The live seams' own parsing.
final class SharedBrowserLiveTests: XCTestCase {
    /// `Target.getTargets` as Chrome 158 answers it: only pages are tabs, and a popup names its opener.
    func testOnlyPageTargetsAreTabsEachWithItsOpener() throws {
        let reply = #"""
        {"id":1,"result":{"targetInfos":[
         {"targetId":"A","type":"page","url":"about:blank","openerId":"","attached":true},
         {"targetId":"B","type":"service_worker","url":"chrome-extension://x/sw.js","attached":false},
         {"targetId":"C","type":"page","url":"","openerId":"A","canAccessOpener":false,"attached":true},
         {"targetId":"D","type":"iframe","url":"chrome-untrusted://new-tab-page/x","attached":false},
         {"targetId":"E","type":"page","url":"data:text/html,x","attached":true}]}}
        """#
        XCTAssertEqual(try LiveSharedBrowserDevTools.pages(inTargets: Data(reply.utf8)),
                       [PageTarget(id: "A"), PageTarget(id: "C", opener: "A"), PageTarget(id: "E")])
        XCTAssertThrowsError(try LiveSharedBrowserDevTools.pages(inTargets: Data(#"{"id":1,"error":{"code":-32601,"message":"no such method"}}"#.utf8))) {
            XCTAssertTrue(String(describing: $0).contains("no such method"), String(describing: $0))
        }
        XCTAssertThrowsError(try LiveSharedBrowserDevTools.pages(inTargets: Data(#"[{"id":"A"}]"#.utf8)))
    }

    func testTheBrowsersSocketIsReadFromItsVersion() throws {
        let version = #"{"Browser":"Chrome/158.0.8127.37","webSocketDebuggerUrl":"ws://127.0.0.1:51367/devtools/browser/aa46"}"#
        XCTAssertEqual(try LiveSharedBrowserDevTools.browserSocket(in: Data(version.utf8)),
                       URL(string: "ws://127.0.0.1:51367/devtools/browser/aa46"))
        XCTAssertThrowsError(try LiveSharedBrowserDevTools.browserSocket(in: Data(#"{"Browser":"x"}"#.utf8)))
    }

    func testTheArgumentsOfAProcessAreItsArgv() throws {
        let argv = try XCTUnwrap(ProcessSnooper.arguments(of: getpid()))
        XCTAssertEqual(argv, CommandLine.arguments)
        XCTAssertNil(ProcessSnooper.arguments(of: 999_999))
    }
}
