import XCTest
@testable import LinkCKit

/// A scripted Graphify: records each command and answers `--version` and the questions from fields.
final class FakeGraphify: @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
        let cwd: URL?
        let environment: [String: String]
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private var recorded: [Call] = []
    var versionResult = ProcessResult(status: 0, stdout: "graphify 0.9.125\n", stderr: "")
    var queryResult = ProcessResult(status: 0, stdout: "NODE greet\n", stderr: "")

    var calls: [Call] { lock.withLock { recorded } }
    var queries: [Call] { calls.filter { $0.arguments.first != "--version" } }

    func run(_ executable: String, _ arguments: [String], _ cwd: URL?, _ environment: [String: String], _ timeout: TimeInterval) throws -> ProcessResult {
        lock.withLock { recorded.append(Call(executable: executable, arguments: arguments, cwd: cwd, environment: environment, timeout: timeout)) }
        return arguments == ["--version"] ? versionResult : queryResult
    }
}

/// The detached builds, played from a test: each one starts as a process that is running, and ends the way the
/// test says, writing what Graphify and the shell around it write into the build's folder.
final class FakeBuilds: @unchecked Sendable {
    enum Ending {
        case succeeds
        case fails(status: Int32, stdout: String, stderr: String)
        case succeedsWithoutAGraph
        case diesWithoutAStatus
    }

    private let lock = NSLock()
    private var startedBuilds: [CodeGraphBuild] = []
    private var running: [pid_t: CodeGraphBuild] = [:]
    /// Builds that are writing what they leave: their process is still there until they are done, as a real one's is
    /// until the shell has written the exit status (`CodeGraphProcesses.live`).
    private var finishing: Set<pid_t> = []
    private var terminatedPids: [pid_t] = []
    /// How a build ends the moment it starts; nil leaves it running until `finish`.
    var endsAtOnce: Ending? = .succeeds
    /// Runs while a build is ending, after it has begun to and before it has written anything: the moment a call
    /// that looks then is the test's to play.
    var whileEnding: (() -> Void)?

    var started: [CodeGraphBuild] { lock.withLock { startedBuilds } }
    var terminated: [pid_t] { lock.withLock { terminatedPids } }
    /// The pid the build started `index`th was given.
    func pid(ofBuild index: Int) -> pid_t { 4000 + pid_t(index) }

    var processes: CodeGraphProcesses {
        CodeGraphProcesses(
            start: { try self.start($0) }, isRunning: { pid in self.lock.withLock { self.running[pid] != nil || self.finishing.contains(pid) } },
            terminate: { pid in self.lock.withLock { self.running[pid] = nil; self.terminatedPids.append(pid) } })
    }

    private func start(_ build: CodeGraphBuild) throws -> pid_t {
        let pid = lock.withLock { () -> pid_t in
            startedBuilds.append(build)
            let pid = self.pid(ofBuild: startedBuilds.count - 1)
            running[pid] = build
            return pid
        }
        if let ending = endsAtOnce { try end(pid, ending) }
        return pid
    }

    /// Ends the build started longest ago that is still running.
    func finish(_ ending: Ending = .succeeds) throws {
        guard let pid = lock.withLock({ running.keys.min() }) else { return XCTFail("no build is running") }
        try end(pid, ending)
    }

    /// `finish`, for a build that may already be over.
    func finishIfRunning(_ ending: Ending = .succeeds) {
        guard let pid = lock.withLock({ running.keys.min() }) else { return }
        try? end(pid, ending)
    }

    private func end(_ pid: pid_t, _ ending: Ending) throws {
        let (build, index) = lock.withLock { () -> (CodeGraphBuild, Int) in
            let build = running.removeValue(forKey: pid)!
            finishing.insert(pid)
            return (build, Int(pid - 4000) + 1)
        }
        defer { lock.withLock { _ = finishing.remove(pid) } }
        whileEnding?()
        func exit(_ status: Int32) throws { try "\(status)\n".write(to: build.exitFile, atomically: true, encoding: .utf8) }
        switch ending {
        case .succeeds:
            try FileManager.default.createDirectory(at: build.output, withIntermediateDirectories: true)
            try "{\"build\": \(index)}".write(to: build.graph, atomically: true, encoding: .utf8)
            try exit(0)
        case .fails(let status, let stdout, let stderr):
            try stdout.write(to: build.stdoutFile, atomically: true, encoding: .utf8)
            try stderr.write(to: build.stderrFile, atomically: true, encoding: .utf8)
            try exit(status)
        case .succeedsWithoutAGraph:
            try exit(0)
        case .diesWithoutAStatus:
            break
        }
    }
}

private final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var naps: [TimeInterval] = []
    /// Runs after each sleep, so a test can have a build end while a call waits.
    var whileWaiting: (@Sendable (Int) -> Void)?

    init(_ date: Date) { current = date }
    var now: Date {
        get { lock.withLock { current } }
        set { lock.withLock { current = newValue } }
    }
    var slept: [TimeInterval] { lock.withLock { naps } }

    func sleep(_ seconds: TimeInterval) {
        let count = lock.withLock { () -> Int in
            current = current.addingTimeInterval(seconds)
            naps.append(seconds)
            return naps.count
        }
        whileWaiting?(count)
    }
}

final class CodeGraphServiceTests: XCTestCase {
    private var temp: URL!
    private var root: URL!
    private var graphs: URL!
    private let head = "13d50ffaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
    private let otherHead = "9999999bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    private let graphify = "/fake/graphify"
    private var fake: FakeGraphify!
    private var builds: FakeBuilds!
    private var clock: Clock!

    override func setUpWithError() throws {
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-code-graph-\(UUID().uuidString)")
        root = temp.appendingPathComponent("money-printer", isDirectory: true)
        graphs = temp.appendingPathComponent("graphs", isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "a".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        fake = FakeGraphify()
        builds = FakeBuilds()
        clock = Clock(Date(timeIntervalSince1970: 1_000_000))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    /// A call waits up to 20 seconds for a build, polling once a second on the test's clock.
    private func codeGraph(git: ScriptedGit, buildWait: TimeInterval = 20, pollInterval: TimeInterval = 1, realSleep: Bool = false) -> CodeGraph {
        let fake = self.fake!
        let clock = self.clock!
        let processes = builds.processes
        var now: @Sendable () -> Date = { clock.now }
        var sleep: @Sendable (TimeInterval) -> Void = { clock.sleep($0) }
        if realSleep {
            now = { Date() }
            sleep = { Thread.sleep(forTimeInterval: $0) }
        }
        let (finalNow, finalSleep) = (now, sleep)
        let run: CodeGraph.Runner = { try fake.run($0, $1, $2, $3, $4) }
        return CodeGraph(
            graphsDirectory: graphs, git: git, run: run, processes: processes, resolveGraphify: { "/fake/graphify" },
            now: finalNow, buildTimeout: 300, queryTimeout: 60, buildWait: buildWait, pollInterval: pollInterval, sleep: finalSleep)
    }

    private func location() -> CodeGraphLocation { CodeGraphLocation(root: root.path, graphsDirectory: graphs) }

    private func ask(_ service: CodeGraph, _ request: CodeGraphRequest = .explain(node: "greet")) throws -> String {
        try service.answer(request, root: root.path, graphify: graphify)
    }

    /// The build started `index`th; a failure, not a crash, when there was none.
    private func started(_ index: Int) throws -> CodeGraphBuild {
        try XCTUnwrap(builds.started.indices.contains(index) ? builds.started[index] : nil, "build \(index) was never started")
    }

    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    private func graphInUse() throws -> String { try String(contentsOf: location().graph, encoding: .utf8) }

    /// A first call starts a build and finds it over at its first poll, a second after it started.
    private let headerAfterOnePoll = "Graph of money-printer at 13d50ff, built 1s ago; edits since then are not in it."
    private let rebuilding = " It is being rebuilt; ask again shortly."

    // MARK: - Building

    func testTheFirstCallStartsADetachedBuildWaitsForItAndAsksTheGraph() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        let text = try ask(service, .query(question: "where is greet", budget: nil))

        let build = try XCTUnwrap(builds.started.first)
        XCTAssertEqual(builds.started.count, 1)
        XCTAssertEqual(build.graphify, graphify)
        XCTAssertEqual(build.root, root.path)
        XCTAssertEqual(build.staging.deletingLastPathComponent(), location().directory)
        XCTAssertTrue(build.staging.lastPathComponent.hasPrefix("build-"), build.staging.path)
        XCTAssertNil(build.seed, "a first build has nothing to start from")

        let question = try XCTUnwrap(fake.queries.first)
        XCTAssertEqual(fake.queries.count, 1)
        XCTAssertEqual(question.executable, graphify)
        XCTAssertEqual(question.arguments, ["query", "where is greet", "--graph", location().graph.path])
        XCTAssertEqual(question.environment, [:])
        XCTAssertEqual(question.cwd, location().directory)
        XCTAssertEqual(question.timeout, 60)
        XCTAssertEqual(text, "\(headerAfterOnePoll)\nNODE greet")
        XCTAssertEqual(try graphInUse(), "{\"build\": 1}")
        XCTAssertFalse(exists(build.staging), "the build's folder is gone once its graph is in place")
        XCTAssertFalse(exists(location().buildRecord))
    }

    func testTheSidecarRecordsTheRootTheHeadTheWorkingTreeWhenItWasBuiltAndGraphifysVersion() throws {
        _ = try ask(codeGraph(git: ScriptedGit(heads: [head], statuses: [" M a.swift"])))
        let sidecar = try XCTUnwrap(try CodeGraphSidecar.read(at: location().sidecar))
        XCTAssertEqual(sidecar.root, root.path)
        XCTAssertEqual(sidecar.head, head)
        XCTAssertEqual(sidecar.builtAt, Date(timeIntervalSince1970: 1_000_000), "when the build started")
        XCTAssertEqual(sidecar.fingerprint.count, 64)
        XCTAssertEqual(sidecar.graphifyVersion, "graphify 0.9.125")
    }

    func testTheBuildRecordNamesTheProcessAndWhatItBuildsFromWhileItRuns() throws {
        builds.endsAtOnce = nil
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M a.swift"]), buildWait: 0)
        _ = try ask(service)
        let record = try XCTUnwrap(try CodeGraphBuildRecord.read(at: location().buildRecord))
        let build = try XCTUnwrap(builds.started.first)
        XCTAssertEqual(record.pid, builds.pid(ofBuild: 0))
        XCTAssertEqual(record.pgid, record.pid)
        XCTAssertEqual(record.root, root.path)
        XCTAssertEqual(record.head, head)
        XCTAssertEqual(record.fingerprint.count, 64)
        XCTAssertEqual(record.graphifyVersion, "graphify 0.9.125")
        XCTAssertEqual(record.startedAt, clock.now)
        XCTAssertEqual(location().directory.appendingPathComponent(record.staging), build.staging)
    }

    func testNothingIsWrittenIntoTheProject() throws {
        let before = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        _ = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), before)
    }

    func testAFreshGraphIsAskedWithoutABuildAndTheHeaderSaysHowOldItIs() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        let slept = clock.slept
        clock.now = clock.now.addingTimeInterval(240)
        let text = try ask(service)

        XCTAssertEqual(builds.started.count, 1)
        XCTAssertEqual(fake.queries.count, 2)
        XCTAssertEqual(text, "Graph of money-printer at 13d50ff, built 4m ago; edits since then are not in it.\nNODE greet")
        XCTAssertEqual(clock.slept, slept, "a fresh graph is not waited for")
    }

    func testTheFirstLineSaysWhenTheGraphIncludesUncommittedChanges() throws {
        let text = try ask(codeGraph(git: ScriptedGit(heads: [head], statuses: [" M a.swift"])))
        XCTAssertTrue(text.hasPrefix("Graph of money-printer at 13d50ff plus uncommitted changes, built 1s ago; edits since then are not in it.\n"), text)
    }

    // MARK: - Waiting for a build

    func testACallWaitsForARunningBuildAndAnswersWhenItEnds() throws {
        builds.endsAtOnce = nil
        clock.whileWaiting = { [builds] count in if count == 3 { try? builds!.finish() } }
        let text = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertEqual(clock.slept, [1, 1, 1])
        XCTAssertEqual(text, "Graph of money-printer at 13d50ff, built 3s ago; edits since then are not in it.\nNODE greet")
    }

    func testACallStillWaitingAfterTheAnswerTimeoutSaysTheGraphIsBeingBuiltAndIsNotAnError() throws {
        builds.endsAtOnce = nil
        let text = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertEqual(LinkCCommand.answerTimeout, 20)
        XCTAssertEqual(clock.slept.reduce(0, +), 20)
        XCTAssertEqual(text, "The code graph for money-printer is being built (started 20s ago). Use search for now and call again shortly.")
        XCTAssertEqual(fake.queries.count, 0)
    }

    func testARunningBuildIsNeverStartedTwice() throws {
        builds.endsAtOnce = nil
        let service = codeGraph(git: ScriptedGit(heads: [head]), buildWait: 2)
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)

        try builds.finish()
        let text = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
        XCTAssertTrue(text.hasSuffix("\nNODE greet"), text)
    }

    // MARK: - A graph behind the working tree

    func testAStaleGraphAnswersAtOnceAndSaysItIsBeingRebuilt() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head, otherHead]))
        _ = try ask(service)
        builds.endsAtOnce = nil

        let slept = clock.slept
        let text = try ask(service)
        XCTAssertEqual(text, "\(headerAfterOnePoll)\(rebuilding)\nNODE greet")
        XCTAssertEqual(clock.slept, slept, "an answer from the graph in use is not held up by the rebuild")
        XCTAssertEqual(builds.started.count, 2)
        XCTAssertEqual((try started(1)).seed, location().output, "a rebuild starts from the graph in use")
        XCTAssertEqual(try graphInUse(), "{\"build\": 1}", "the graph in use is not touched while the build runs")
        XCTAssertTrue(exists(location().buildRecord))
    }

    func testARebuildThatIsAlreadyRunningIsNotStartedAgainAndTheStaleGraphStillAnswers() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head, otherHead]))
        _ = try ask(service)
        builds.endsAtOnce = nil
        _ = try ask(service)
        let text = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
        XCTAssertTrue(text.contains(rebuilding), text)
    }

    func testAFinishedRebuildIsSwappedIntoPlaceByTheNextCall() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head, otherHead]))
        _ = try ask(service)
        builds.endsAtOnce = nil
        _ = try ask(service)
        let staging = (try started(1)).staging
        try builds.finish()

        let text = try ask(service)
        XCTAssertEqual(text, "Graph of money-printer at 9999999, built 0s ago; edits since then are not in it.\nNODE greet")
        XCTAssertEqual(builds.started.count, 2)
        XCTAssertEqual(try graphInUse(), "{\"build\": 2}")
        XCTAssertFalse(exists(staging))
        XCTAssertFalse(exists(location().buildRecord))
        XCTAssertEqual(try CodeGraphSidecar.read(at: location().sidecar)?.head, otherHead)
    }

    func testANewlyModifiedFileRebuildsTheGraph() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: ["", "", " M a.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    /// The status of an already modified file does not change when it is edited again, so its size and time do the telling.
    func testEditingAnAlreadyModifiedFileRebuildsTheGraph() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M a.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)

        try "a longer line".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2, "the rebuild is in place and the tree is as it was built")

        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 42)],
                                              ofItemAtPath: root.appendingPathComponent("a.swift").path)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 3)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 3)
    }

    /// Git is asked to list each untracked file, so an edit to one file in a new folder is seen as that file's.
    func testEditingAFileInAnUntrackedFolderRebuildsTheGraph() throws {
        let folder = root.appendingPathComponent("Feature", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try "a".write(to: folder.appendingPathComponent("x.swift"), atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: ["?? Feature/x.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)

        // In place, so the folder's own modification time stays as it was.
        let file = try FileHandle(forWritingTo: folder.appendingPathComponent("x.swift"))
        try file.truncate(atOffset: 0)
        try file.write(contentsOf: Data("a longer line".utf8))
        try file.close()
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    func testEditingAnUntrackedCodeFileRebuildsTheGraph() throws {
        try "a".write(to: root.appendingPathComponent("new.swift"), atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: ["?? new.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
        try "a longer line".write(to: root.appendingPathComponent("new.swift"), atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    /// A tool that rewrites its own files all day (a hook's state folder, a notes file) must not make every call a rebuild.
    func testRewritingAFileGraphifyDoesNotIndexCausesNoRebuild() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".omc"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Feature/.cache"), withIntermediateDirectories: true)
        let rewritten = [root.appendingPathComponent("notes.md"), root.appendingPathComponent(".omc/state.json"),
                         root.appendingPathComponent("Feature/data.txt"), root.appendingPathComponent("Feature/.cache/x.swift")]
        for file in rewritten { try "one".write(to: file, atomically: true, encoding: .utf8) }
        let status = "?? notes.md\n?? .omc/state.json\n?? Feature/data.txt\n?? Feature/.cache/x.swift\n M .claude/worktrees/task/a.swift"
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [status]))
        let first = try ask(service)
        XCTAssertFalse(first.contains("uncommitted"), "nothing graphify reads is uncommitted: \(first)")

        for file in rewritten { try "a longer rewrite".write(to: file, atomically: true, encoding: .utf8) }
        let again = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
        XCTAssertEqual(try CodeGraphSidecar.read(at: location().sidecar)?.fingerprint, "")
        XCTAssertFalse(again.contains("uncommitted"), again)
    }

    /// The working tree is read with each untracked file listed, and the folders Graphify skips left out of the list:
    /// a folded `?? folder/` line hides an edit inside it, and a folder like `node_modules` can hold a hundred thousand files.
    func testTheWorkingTreeIsReadWithEachUntrackedFileListedAndTheFoldersGraphifySkipsLeftOut() throws {
        let git = ScriptedGit(heads: [head])
        _ = try ask(codeGraph(git: git))
        XCTAssertEqual(git.untrackedFileListings, [CodeGraphWorkingTree.skippedFolderNames])
        XCTAssertEqual(git.plainStatusCalls, 0, "the plain status folds a new folder into one line")
        XCTAssertTrue(CodeGraphWorkingTree.skippedFolderNames.contains("node_modules"))
        XCTAssertTrue(CodeGraphWorkingTree.skippedFolderNames.contains(".omc"))
    }

    /// A file that cannot be read cannot be told to be a script, so it is not one; it does not fail every call.
    func testAnUnreadableExtensionlessFileIsNotAScriptAndDoesNotFailTheCall() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let locked = root.appendingPathComponent("bin/locked")
        try "#!/bin/sh\n".write(to: locked, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }

        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: ["?? bin/locked"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
        XCTAssertEqual(try CodeGraphSidecar.read(at: location().sidecar)?.fingerprint, "", "it is no change Graphify reads")
    }

    func testEditingAFileUnderOmcCausesNoRebuild() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(".omc"), withIntermediateDirectories: true)
        let state = root.appendingPathComponent(".omc/state.json")
        try "{}".write(to: state, atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: ["?? .omc/state.json"]))
        _ = try ask(service)
        try "{\"edited\": true}".write(to: state, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
    }

    /// Graphify indexes a project's workflows and tool settings, so an edit to one makes the graph stale.
    func testEditingAWorkflowUnderDotGithubMakesTheGraphStale() throws {
        let workflow = root.appendingPathComponent(".github/workflows/ci.yml")
        try FileManager.default.createDirectory(at: workflow.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "on: push".write(to: workflow, atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M .github/workflows/ci.yml"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
        try "on: [push, pull_request]".write(to: workflow, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    /// Graphify reads package manifests whatever their extension.
    func testEditingAPackageManifestMakesTheGraphStale() throws {
        let manifest = root.appendingPathComponent("pyproject.toml")
        try "[project]".write(to: manifest, atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M pyproject.toml"]))
        _ = try ask(service)
        try "[project]\nname = \"x\"".write(to: manifest, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    /// Graphify reads an extensionless file that starts with a shebang as code; any other extensionless file is not.
    func testEditingAnExtensionlessScriptMakesTheGraphStaleButAnExtensionlessTextFileDoesNot() throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        let script = root.appendingPathComponent("bin/tool")
        let makefile = root.appendingPathComponent("Makefile")
        try "#!/bin/sh\necho one\n".write(to: script, atomically: true, encoding: .utf8)
        try "all:\n".write(to: makefile, atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M bin/tool\n M Makefile"]))
        _ = try ask(service)
        try "all:\n\techo more\n".write(to: makefile, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1, "an extensionless file with no shebang is not code")
        try "#!/bin/sh\necho two, longer\n".write(to: script, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    /// A deleted extensionless file cannot be read for a shebang, so it counts: it may have been a script.
    func testADeletedExtensionlessFileCounts() throws {
        let text = try ask(codeGraph(git: ScriptedGit(heads: [head], statuses: [" D bin/old-tool"])))
        XCTAssertTrue(text.contains(" plus uncommitted changes, "), text)
    }

    func testAModifiedFileThatWasDeletedIsStampedAsMissingNotAnError() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" D gone.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
    }

    func testAFileWithANonAsciiNameIsStampedFromItsRealPath() throws {
        let file = root.appendingPathComponent("café.swift")
        try "a".write(to: file, atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M café.swift"]))
        _ = try ask(service)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 1)
        try "a longer line".write(to: file, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2, "an edit shows only if the stamp read the file, not a \"missing\" one")
    }

    /// `git status --porcelain` names files from the repository's top, whatever folder it runs in.
    func testARootInsideARepositoryStampsTheModifiedFilesFromTheRepositoryTop() throws {
        let package = root.appendingPathComponent("pkg", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        try "a".write(to: package.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M pkg/b.swift"]))
        _ = try service.answer(.explain(node: "b"), root: package.path, graphify: graphify)
        _ = try service.answer(.explain(node: "b"), root: package.path, graphify: graphify)
        XCTAssertEqual(builds.started.count, 1)

        try "a longer line".write(to: package.appendingPathComponent("b.swift"), atomically: true, encoding: .utf8)
        _ = try service.answer(.explain(node: "b"), root: package.path, graphify: graphify)
        XCTAssertEqual(builds.started.count, 2)
    }

    // MARK: - A graph that cannot be used

    func testAGraphWhoseSidecarCannotBeReadIsBuiltAgainFromNothing() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        try "not json".write(to: location().sidecar, atomically: true, encoding: .utf8)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
        XCTAssertNil((try started(1)).seed, "nothing vouches for the graph in use, so nothing starts from it")
        XCTAssertNotNil(try CodeGraphSidecar.read(at: location().sidecar))
    }

    func testAGraphBuiltByAnotherGraphifyVersionIsRebuiltNotAnsweredFrom() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        fake.versionResult = ProcessResult(status: 0, stdout: "graphify 0.9.126\n", stderr: "")

        let text = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
        XCTAssertNil((try started(1)).seed)
        XCTAssertEqual(try graphInUse(), "{\"build\": 2}")
        XCTAssertEqual(try CodeGraphSidecar.read(at: location().sidecar)?.graphifyVersion, "graphify 0.9.126")
        XCTAssertEqual(text, "\(headerAfterOnePoll)\nNODE greet")
    }

    func testAVersionGraphifyCannotReportIsAnErrorAndNothingStarts() {
        fake.versionResult = ProcessResult(status: 1, stdout: "", stderr: "error: boom\n")
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            XCTAssertEqual($0.localizedDescription, "could not read the Graphify version: `/fake/graphify --version` exited 1: error: boom")
        }
        XCTAssertEqual(builds.started.count, 0)
    }

    func testAGraphThatCannotBeLoadedLosesItsRecordSoTheNextCallBuildsAgain() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        fake.queryResult = ProcessResult(status: 1, stdout: "", stderr: "error: could not load graph: bad json\n")
        XCTAssertThrowsError(try ask(service)) {
            XCTAssertTrue($0.localizedDescription.hasSuffix("exited 1: error: could not load graph: bad json"), $0.localizedDescription)
        }
        XCTAssertFalse(exists(location().sidecar))

        fake.queryResult = ProcessResult(status: 0, stdout: "NODE greet\n", stderr: "")
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    func testAnyOtherFailureToAnswerKeepsTheRecord() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        fake.queryResult = ProcessResult(status: 1, stdout: "", stderr: "error: something else\n")
        XCTAssertThrowsError(try ask(service))
        XCTAssertTrue(exists(location().sidecar))
    }

    // MARK: - A build that goes wrong

    func testABuildThatFailsIsAnErrorNamingTheCommandAndStderrAndNoGraphIsAsked() throws {
        builds.endsAtOnce = .fails(status: 1, stdout: "scanning...\n", stderr: "error: path not found: /x\n")
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            let message = $0.localizedDescription
            XCTAssertTrue(message.hasPrefix("could not build the code graph: `GRAPHIFY_BACKEND=none /fake/graphify extract \(root.path) --code-only --out "), message)
            XCTAssertTrue(message.hasSuffix(" exited 1: error: path not found: /x; it is tried again in 60 s."), message)
        }
        XCTAssertEqual(fake.queries.count, 0)
        XCTAssertFalse(exists((try started(0)).staging))
        XCTAssertFalse(exists(location().buildRecord))
    }

    func testABuildThatFailsWithNothingOnStderrReportsTheTailOfStdout() {
        builds.endsAtOnce = .fails(status: 1, stdout: "step 1\nTraceback (most recent call last):\nValueError: boom\n", stderr: "")
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            XCTAssertTrue($0.localizedDescription.hasSuffix(" exited 1: step 1 Traceback (most recent call last): ValueError: boom; it is tried again in 60 s."), $0.localizedDescription)
        }
    }

    /// The graph in use is not overwritten by a build, so a failed rebuild leaves it as it was: it answers, its first
    /// line saying the rebuild failed, and no other build starts until the backoff is over.
    func testAFailedRebuildAnswersFromTheEarlierGraphNamingTheFailureAndBuildsAgainOnlyAfterTheBackoff() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head, otherHead]))
        _ = try ask(service)
        builds.endsAtOnce = nil
        _ = try ask(service)
        try builds.finish(.fails(status: 1, stdout: "", stderr: "boom"))

        let first = try ask(service)
        let firstLine = try XCTUnwrap(first.components(separatedBy: "\n").first)
        XCTAssertTrue(firstLine.hasPrefix("Graph of money-printer at 13d50ff, built "), firstLine)
        XCTAssertTrue(firstLine.hasSuffix(" The rebuild failed (exited 1: boom); it is tried again in 60 s."), firstLine)
        XCTAssertFalse(first.contains(rebuilding), first)
        XCTAssertTrue(first.hasSuffix("\nNODE greet"), "the graph in use still answers: \(first)")
        XCTAssertEqual(try graphInUse(), "{\"build\": 1}")
        XCTAssertEqual(builds.started.count, 2)

        clock.now = clock.now.addingTimeInterval(CodeGraph.failureBackoff - 15)
        let later = try ask(service)
        XCTAssertTrue(later.components(separatedBy: "\n")[0].hasSuffix("it is tried again in 15 s."), later)
        XCTAssertEqual(builds.started.count, 2, "no build starts during the backoff")

        clock.now = clock.now.addingTimeInterval(15)
        let after = try ask(service)
        XCTAssertEqual(builds.started.count, 3, "a build starts once the backoff is over")
        XCTAssertTrue(after.contains(rebuilding), after)
    }

    func testTheBackoffIsSixtySeconds() {
        XCTAssertEqual(CodeGraph.failureBackoff, 60)
    }

    /// With no graph to answer from, the failure is the call's error each time, saying when the next build is tried,
    /// and nothing is built meanwhile.
    func testAFailedFirstBuildIsTheErrorOfEveryCallDuringTheBackoffAndBuildsAgainAfterIt() throws {
        builds.endsAtOnce = .fails(status: 1, stdout: "", stderr: "error: path not found: /x\n")
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        for (wait, left) in [(0.0, 60), (25.0, 35)] {
            clock.now = clock.now.addingTimeInterval(wait)
            XCTAssertThrowsError(try ask(service)) {
                XCTAssertTrue($0.localizedDescription.hasPrefix("could not build the code graph: `"), $0.localizedDescription)
                XCTAssertTrue($0.localizedDescription.hasSuffix(" exited 1: error: path not found: /x; it is tried again in \(left) s."), $0.localizedDescription)
            }
        }
        XCTAssertEqual(builds.started.count, 1)

        clock.now = clock.now.addingTimeInterval(CodeGraph.failureBackoff)
        builds.endsAtOnce = .succeeds
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
        XCTAssertFalse(exists(location().failure), "a build that starts clears the failure")
    }

    /// The backoff is for the same state: a new commit or an edit is a new reason to build.
    func testAChangedCommitIsBuiltAtOnceDuringTheBackoff() throws {
        builds.endsAtOnce = .fails(status: 1, stdout: "", stderr: "boom")
        let service = codeGraph(git: ScriptedGit(heads: [head, head, otherHead]))
        XCTAssertThrowsError(try ask(service))
        XCTAssertThrowsError(try ask(service))
        XCTAssertEqual(builds.started.count, 1)

        builds.endsAtOnce = .succeeds
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    /// An edit made during the backoff is a new working tree, so it is built at once too.
    func testAChangedWorkingTreeIsBuiltAtOnceDuringTheBackoff() throws {
        builds.endsAtOnce = .fails(status: 1, stdout: "", stderr: "boom")
        let service = codeGraph(git: ScriptedGit(heads: [head], statuses: [" M a.swift"]))
        XCTAssertThrowsError(try ask(service))
        XCTAssertThrowsError(try ask(service))
        XCTAssertEqual(builds.started.count, 1, "the same working tree waits out the backoff")

        try "a longer a.swift".write(to: root.appendingPathComponent("a.swift"), atomically: true, encoding: .utf8)
        builds.endsAtOnce = .succeeds
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2)
    }

    /// A failure dated in the future (a clock that was set back) is no reason to wait: the backoff counts forward only.
    func testAFailureDatedInTheFutureDoesNotHoldTheBackoff() throws {
        try FileManager.default.createDirectory(at: location().directory, withIntermediateDirectories: true)
        try CodeGraphFailure(
            head: head, fingerprint: "", graphifyVersion: "graphify 0.9.125", reason: "left by a clock that ran ahead",
            failedAt: clock.now.addingTimeInterval(3600)).write(to: location().failure)
        _ = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertEqual(builds.started.count, 1)
    }

    /// A failed build's record that cannot be removed is the error, and the failure is not recorded: it would be
    /// found again by every call, and each would start the backoff over.
    func testABuildRecordThatCannotBeRemovedIsTheErrorAndTheFailureIsNotRecorded() throws {
        builds.endsAtOnce = nil
        let service = codeGraph(git: ScriptedGit(heads: [head]), buildWait: 0)
        _ = try ask(service)
        try builds.finish(.fails(status: 1, stdout: "", stderr: "boom"))
        let record = location().buildRecord
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: record.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: record.path) }

        for _ in 0..<2 {
            XCTAssertThrowsError(try ask(service)) {
                XCTAssertTrue($0.localizedDescription.hasPrefix("could not remove \(record.path)"), $0.localizedDescription)
            }
            XCTAssertFalse(exists(location().failure), "the failure is not recorded")
        }
        XCTAssertEqual(builds.started.count, 1)
    }

    func testABuildThatExitsCleanlyButWritesNoGraphIsAnError() {
        builds.endsAtOnce = .succeedsWithoutAGraph
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            XCTAssertTrue($0.localizedDescription.contains("wrote no graph"), $0.localizedDescription)
        }
        XCTAssertFalse(exists(location().buildRecord))
    }

    func testABuildWhoseProcessIsGoneWithoutAStatusIsAnErrorAndIsCleanedUp() throws {
        builds.endsAtOnce = nil
        let service = codeGraph(git: ScriptedGit(heads: [head]), buildWait: 0)
        _ = try ask(service)
        let staging = (try started(0)).staging
        try builds.finish(.diesWithoutAStatus)

        XCTAssertThrowsError(try ask(service)) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("could not build the code graph: `GRAPHIFY_BACKEND=none /fake/graphify extract"), $0.localizedDescription)
            XCTAssertTrue($0.localizedDescription.hasSuffix("stopped before it finished; it is tried again in 60 s."), $0.localizedDescription)
        }
        XCTAssertFalse(exists(staging))
        XCTAssertFalse(exists(location().buildRecord))
        clock.now = clock.now.addingTimeInterval(CodeGraph.failureBackoff)
        _ = try ask(service)
        XCTAssertEqual(builds.started.count, 2, "once the backoff is over, the next call starts a build of its own")
    }

    func testABuildThatRunsPastTheBuildTimeoutIsStoppedAndIsAnError() throws {
        builds.endsAtOnce = nil
        let service = codeGraph(git: ScriptedGit(heads: [head]), buildWait: 0)
        _ = try ask(service)
        clock.now = clock.now.addingTimeInterval(301)

        XCTAssertThrowsError(try ask(service)) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("could not build the code graph: `GRAPHIFY_BACKEND=none /fake/graphify extract"), $0.localizedDescription)
            XCTAssertTrue($0.localizedDescription.hasSuffix("did not finish within 300 seconds; it is tried again in 60 s."), $0.localizedDescription)
        }
        XCTAssertEqual(builds.terminated, [builds.pid(ofBuild: 0)])
        XCTAssertFalse(exists(location().buildRecord))
    }

    func testAnAbandonedBuildFolderIsRemovedWhenABuildStarts() throws {
        let abandoned = location().directory.appendingPathComponent("build-left-behind", isDirectory: true)
        try FileManager.default.createDirectory(at: abandoned, withIntermediateDirectories: true)
        try "x".write(to: abandoned.appendingPathComponent("stdout.log"), atomically: true, encoding: .utf8)
        _ = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertFalse(exists(abandoned))
    }

    // MARK: - Pruning

    private func record(_ name: String, root recorded: String?) throws -> URL {
        let folder = graphs.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let recorded {
            try CodeGraphSidecar(root: recorded, head: "a", fingerprint: "", builtAt: Date(), graphifyVersion: "graphify 0.9.125")
                .write(to: folder.appendingPathComponent("sidecar.json"))
        }
        return folder
    }

    func testStartingABuildRemovesTheGraphsOfRootsThatNoLongerExist() throws {
        let gone = try record("gone", root: temp.appendingPathComponent("deleted-checkout").path)
        let kept = try record("kept", root: temp.path)
        let unrecorded = try record("unrecorded", root: nil)
        try "x".write(to: graphs.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        _ = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertFalse(exists(gone))
        XCTAssertTrue(exists(kept))
        XCTAssertTrue(exists(unrecorded), "a folder with no record may be one being made")
        XCTAssertTrue(exists(graphs.appendingPathComponent("note.txt")))
        XCTAssertTrue(exists(location().directory))
    }

    func testNothingIsPrunedByACallThatStartsNoBuild() throws {
        let service = codeGraph(git: ScriptedGit(heads: [head]))
        _ = try ask(service)
        let gone = try record("gone", root: temp.appendingPathComponent("deleted-checkout").path)
        _ = try ask(service)
        XCTAssertTrue(exists(gone))
    }

    // MARK: - Answers

    func testALongAnswerIsCutAndSaysSo() throws {
        fake.queryResult = ProcessResult(status: 0, stdout: (1...3000).map { "line \($0)" }.joined(separator: "\n"), stderr: "")
        let text = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        let answer = text.dropFirst(headerAfterOnePoll.count + 1)
        XCTAssertTrue(answer.contains("… truncated: "), String(answer.suffix(200)))
        XCTAssertLessThanOrEqual(answer.count, CodeGraph.outputLimit + 200)
    }

    func testAQuestionGraphifyFailsOnIsAnErrorWithItsStderr() {
        fake.queryResult = ProcessResult(status: 1, stdout: "", stderr: "error: something else")
        XCTAssertThrowsError(try ask(codeGraph(git: ScriptedGit(heads: [head])))) {
            XCTAssertTrue($0.localizedDescription.hasSuffix(" exited 1: error: something else"), $0.localizedDescription)
        }
    }

    func testAnAmbiguousNameComesBackAsTheAnswer() throws {
        fake.queryResult = ProcessResult(status: 3, stdout: "Ambiguous: 'greet' matches 2 nodes in different files.\n", stderr: "")
        let text = try ask(codeGraph(git: ScriptedGit(heads: [head])))
        XCTAssertTrue(text.hasSuffix("\nAmbiguous: 'greet' matches 2 nodes in different files."), text)
    }

    /// A call waits for a build as long as the `linkc` command waits for linkC's answer.
    func testTheLiveServiceWaitsForABuildAsLongAsTheLinkcCommandWaitsForAnAnswer() {
        XCTAssertEqual(CodeGraph.live.buildWait, LinkCCommand.answerTimeout)
    }

    func testTheLiveRunnerGivesAQuestionNullAsItsStandardInput() throws {
        let result = try CodeGraph.liveRunner(
            "/bin/sh", ["-c", "if test /dev/fd/0 -ef /dev/null; then echo null; else echo other; fi"], nil, [:], 5)
        XCTAssertEqual(result.stdout, "null\n")
    }

    // MARK: - What cannot be answered

    func testAFolderOutsideAGitRepositoryIsRefusedBeforeAnythingRuns() throws {
        let loose = temp.appendingPathComponent("loose", isDirectory: true)
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)
        XCTAssertThrowsError(try codeGraph(git: ScriptedGit(heads: [head])).answer(.explain(node: "x"), root: loose.path, graphify: graphify)) {
            XCTAssertEqual($0.localizedDescription, "linkc_code_graph needs a git repository, and \(loose.path) is not in one")
        }
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(builds.started.count, 0)
    }

    func testAGitFailureIsAnErrorNotABuildFromNothing() {
        let git = ScriptedGit(heads: [head])
        git.error = LinkCError.process("git rev-parse HEAD exited 128: fatal: ambiguous argument 'HEAD'")
        XCTAssertThrowsError(try ask(codeGraph(git: git))) {
            XCTAssertTrue($0.localizedDescription.contains("ambiguous argument 'HEAD'"), $0.localizedDescription)
        }
        XCTAssertEqual(fake.calls, [])
        XCTAssertEqual(builds.started.count, 0)
    }

    // MARK: - Callers at once

    /// A call that looks while a build ends sees a build still running, then a graph, never a failure: a real build
    /// writes its exit status before its process is gone (`CodeGraphProcesses.live`), and a call settles it under the
    /// lock, whole.
    func testACallThatLooksWhileABuildEndsFindsItStillRunningNotFailed() throws {
        builds.endsAtOnce = nil
        let service = codeGraph(git: ScriptedGit(heads: [head]), buildWait: 0)
        _ = try ask(service)
        let during = LockedBox<Result<String, any Error>?>(nil)
        builds.whileEnding = { during.value = Result { try self.ask(service) } }
        try builds.finish()

        let text = try XCTUnwrap(during.value).get()
        XCTAssertTrue(text.contains("is being built"), text)
        XCTAssertFalse(exists(location().failure))
        XCTAssertTrue(try ask(service).hasPrefix("Graph of money-printer"), "the finished build is found by the next call")
        XCTAssertEqual(builds.started.count, 1)
    }


    func testTwoCallersAtOnceStartOneBuildAndBothAreAnswered() throws {
        builds.endsAtOnce = nil
        let service = codeGraph(git: ScriptedGit(heads: [head]), pollInterval: 0.02, realSleep: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [builds] in builds!.finishIfRunning() }
        let outcomes = LockedBox<[Result<String, any Error>]>([])
        let lock = NSLock()
        let (rootPath, graphifyPath) = (root.path, graphify)
        DispatchQueue.concurrentPerform(iterations: 2) { _ in
            let outcome = Result { try service.answer(.explain(node: "greet"), root: rootPath, graphify: graphifyPath) }
            lock.withLock { outcomes.value.append(outcome) }
        }
        XCTAssertEqual(outcomes.value.count, 2)
        for outcome in outcomes.value { XCTAssertNoThrow(try outcome.get()) }
        XCTAssertEqual(builds.started.count, 1)
        XCTAssertEqual(fake.queries.count, 2)
    }
}
