import XCTest
@testable import LinkCKit

/// `CodeGraphProcesses.live` with a shell script standing in for Graphify: the build runs detached, in its
/// own process group, at a lowered priority, with no stdin, and leaves its status where the next call finds it.
final class CodeGraphProcessesTests: XCTestCase {
    private var temp: URL!
    private var staging: URL!

    override func setUpWithError() throws {
        temp = URL(fileURLWithPath: ProjectPath.canonical(
            FileManager.default.temporaryDirectory.appendingPathComponent("linkc-processes-\(UUID().uuidString)").path))
        staging = temp.appendingPathComponent("build-1", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: temp)
    }

    /// A stand-in for `graphify extract <root> --code-only --out <staging>` running `body`.
    private func fakeGraphify(_ body: String) throws -> String {
        let script = temp.appendingPathComponent("graphify")
        try "#!/bin/sh\nout=\"$5\"\n\(body)\n".write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return script.path
    }

    private func build(_ graphify: String, seed: URL? = nil) -> CodeGraphBuild {
        CodeGraphBuild(graphify: graphify, root: temp.path, staging: staging, seed: seed)
    }

    private func waitForExit(of build: CodeGraphBuild) throws -> String {
        let deadline = Date().addingTimeInterval(15)
        while !FileManager.default.fileExists(atPath: build.exitFile.path) {
            guard Date() < deadline else { throw LinkCError.process("the build did not finish within 15 seconds: no exit file at \(build.exitFile.path)") }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return try String(contentsOf: build.exitFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func testABuildRunsInItsOwnProcessGroupAtALoweredPriorityWithNoStdinAndTheBuildEnvironment() throws {
        let build = build(try fakeGraphify("""
        mkdir -p "$out/graphify-out" && echo '{}' > "$out/graphify-out/graph.json"
        echo "pgid=$(ps -o pgid= -p $$ | tr -d ' ')"
        echo "nice=$(ps -o nice= -p $$ | tr -d ' ')"
        if test /dev/fd/0 -ef /dev/null; then echo stdin=null; else echo stdin=other; fi
        echo "backend=$GRAPHIFY_BACKEND"
        echo "args=$*"
        echo "problem" >&2
        """))
        let pid = try CodeGraphProcesses.live.start(build)
        XCTAssertEqual(try waitForExit(of: build), "0")

        let log = try String(contentsOf: build.stdoutFile, encoding: .utf8)
        XCTAssertTrue(log.contains("pgid=\(pid)\n"), "the build leads its own group: \(log)")
        let nice = try XCTUnwrap(log.split(separator: "\n").first { $0.hasPrefix("nice=") }.flatMap { Int($0.dropFirst(5)) })
        // `nice -n 10` adds to the caller's own niceness, which is not 0 everywhere (CI runs tests at -10).
        let own = Int(getpriority(PRIO_PROCESS, 0))
        XCTAssertEqual(nice, min(own + 10, Int(PRIO_MAX)), "the build runs 10 lower than linkC (\(own)): \(log)")
        XCTAssertTrue(log.contains("stdin=null\n"), log)
        XCTAssertTrue(log.contains("backend=none\n"), log)
        XCTAssertTrue(log.contains("args=extract \(temp.path) --code-only --out \(staging.path)\n"), log)
        XCTAssertEqual(try String(contentsOf: build.stderrFile, encoding: .utf8), "problem\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: build.graph.path))
    }

    func testStartReturnsAtOnceWhileTheBuildGoesOn() throws {
        let build = build(try fakeGraphify("sleep 2"))
        let started = Date()
        let pid = try CodeGraphProcesses.live.start(build)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertTrue(CodeGraphProcesses.live.isRunning(pid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: build.exitFile.path))
        XCTAssertEqual(try waitForExit(of: build), "0")
        let deadline = Date().addingTimeInterval(5)
        while CodeGraphProcesses.live.isRunning(pid), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(CodeGraphProcesses.live.isRunning(pid), "a finished build is reaped, not left as a zombie")
    }

    func testTheExitStatusOfAFailedBuildIsLeftInTheExitFile() throws {
        let build = build(try fakeGraphify("echo 'error: path not found' >&2; exit 7"))
        _ = try CodeGraphProcesses.live.start(build)
        XCTAssertEqual(try waitForExit(of: build), "7")
        XCTAssertEqual(try String(contentsOf: build.stderrFile, encoding: .utf8), "error: path not found\n")
    }

    func testTerminatingStopsTheBuildAndEverythingItStartedWithoutAnExitFile() throws {
        let build = build(try fakeGraphify("sleep 30"))
        let pid = try CodeGraphProcesses.live.start(build)
        XCTAssertTrue(CodeGraphProcesses.live.isRunning(pid))
        CodeGraphProcesses.live.terminate(pid)
        let deadline = Date().addingTimeInterval(5)
        while CodeGraphProcesses.live.isRunning(pid), Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertFalse(CodeGraphProcesses.live.isRunning(pid))
        XCTAssertFalse(FileManager.default.fileExists(atPath: build.exitFile.path))
    }

    /// A first build has nothing to start from; a rebuild starts from a copy of the graph in use, so Graphify reads only what changed.
    func testARebuildStartsFromACopyOfTheEarlierOutputAndLeavesTheEarlierOutputAlone() throws {
        let earlier = temp.appendingPathComponent("graphify-out", isDirectory: true)
        try FileManager.default.createDirectory(at: earlier, withIntermediateDirectories: true)
        try "earlier".write(to: earlier.appendingPathComponent("graph.json"), atomically: true, encoding: .utf8)
        let build = build(try fakeGraphify("""
        echo "seen=$(cat "$out/graphify-out/graph.json" 2>/dev/null)"
        echo changed > "$out/graphify-out/graph.json"
        """), seed: earlier)
        _ = try CodeGraphProcesses.live.start(build)
        XCTAssertEqual(try waitForExit(of: build), "0")
        XCTAssertEqual(try String(contentsOf: build.stdoutFile, encoding: .utf8), "seen=earlier\n")
        XCTAssertEqual(try String(contentsOf: earlier.appendingPathComponent("graph.json"), encoding: .utf8), "earlier")
    }

    /// A process Graphify started that outlives it (a worker pool that did not wind up) would otherwise stay for good.
    func testWhatABuildLeavesRunningIsStoppedWhenItEnds() throws {
        let straggler = temp.appendingPathComponent("straggler.pid")
        let build = build(try fakeGraphify("""
        sleep 60 &
        echo $! > '\(straggler.path)'
        """))
        _ = try CodeGraphProcesses.live.start(build)
        XCTAssertEqual(try waitForExit(of: build), "0")
        let pid = try XCTUnwrap(pid_t(String(contentsOf: straggler, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        let deadline = Date().addingTimeInterval(5)
        while kill(pid, 0) == 0, Date() < deadline { Thread.sleep(forTimeInterval: 0.05) }
        XCTAssertEqual(kill(pid, 0), -1, "the straggler is still running")
        XCTAssertEqual(errno, ESRCH)
    }

    /// The pid and group a stale record names may belong to something else by now: only a build's own shell counts.
    func testAPidThatIsNotABuildIsNotRunningAndIsNeverSignalled() throws {
        let null = open("/dev/null", O_WRONLY)
        defer { close(null) }
        let stranger = try LiveProcessRunner.spawnGroupLeader(
            executable: "/bin/sleep", args: ["60"], cwd: nil, stdout: null, stderr: null, inheritsStdin: false)
        defer {
            kill(-stranger, SIGKILL)
            var status: Int32 = 0
            waitpid(stranger, &status, 0)
        }
        XCTAssertFalse(CodeGraphProcesses.live.isRunning(stranger))
        CodeGraphProcesses.live.terminate(stranger)
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(kill(stranger, 0), 0, "a process that is not a build was signalled")
    }

    func testAGraphifyThatIsGoneIsAFailedBuildWithItsReasonInTheLog() throws {
        let build = build("/nonexistent/graphify")
        _ = try CodeGraphProcesses.live.start(build)
        XCTAssertEqual(try waitForExit(of: build), "127")
        XCTAssertTrue(try String(contentsOf: build.stderrFile, encoding: .utf8).contains("/nonexistent/graphify"))
    }
}
