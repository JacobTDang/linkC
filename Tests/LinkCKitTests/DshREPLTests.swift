import XCTest
@testable import LinkCKit

/// The REPL against a fake `dsh` script that replays the captured events (Fixtures/dsh): what it runs,
/// what it prints, and how it ends a run.
final class DshREPLTests: XCTestCase {
    private var dir: URL!
    private var overlays: URL!
    private var watchdog: RunWatchdog!

    override func setUpWithError() throws {
        watchdog = RunWatchdog(after: 30)
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("dsh-repl-\(UUID().uuidString)", isDirectory: true)
        overlays = dir.appendingPathComponent("overlays", isDirectory: true)
        try FileManager.default.createDirectory(at: overlays, withIntermediateDirectories: true)
        let script = """
            #!/bin/sh
            n=1
            while [ -e "$FAKE_DSH_DIR/argv-$n" ]; do n=$((n+1)); done
            dir="$FAKE_DSH_DIR"
            printf '%s\\n' "$@" > "$dir/argv-$n"
            prev=""
            for a in "$@"; do
              if [ "$prev" = "--patch" ]; then cp "$a" "$dir/overlay-$n"; stat -f %Lp "$a" > "$dir/mode-$n"; fi
              prev="$a"
            done
            realpath . > "$dir/cwd-$n"
            cat > "$dir/stdin-$n"
            if [ -e "$dir/script-$n" ]; then . "$dir/script-$n"; fi
            if [ -e "$dir/out-$n" ]; then cat "$dir/out-$n"; fi
            if [ -e "$dir/err-$n" ]; then cat "$dir/err-$n" >&2; fi
            if [ -e "$dir/exit-$n" ]; then exit "$(cat "$dir/exit-$n")"; fi
            exit 0
            """
        try script.write(to: dir.appendingPathComponent("dsh"), atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appendingPathComponent("dsh").path)
    }

    override func tearDownWithError() throws {
        let stopped = watchdog.disarm()
        try? FileManager.default.removeItem(at: dir)
        XCTAssertFalse(stopped, "a run did not end within the time a test is given, and was stopped")
    }

    // MARK: - Harness

    /// Gives run `n` the fixture's events (and exit status, standard error, or a script of its own).
    private func script(run n: Int, fixture: String? = nil, stderr: String? = nil, exit status: Int? = nil, shell: String? = nil) throws {
        if let fixture {
            let url = try XCTUnwrap(Bundle.module.url(forResource: "dsh-\(fixture)", withExtension: "jsonl"), fixture)
            try FileManager.default.copyItem(at: url, to: dir.appendingPathComponent("out-\(n)"))
        }
        if let stderr { try stderr.write(to: dir.appendingPathComponent("err-\(n)"), atomically: true, encoding: .utf8) }
        if let status { try "\(status)".write(to: dir.appendingPathComponent("exit-\(n)"), atomically: true, encoding: .utf8) }
        if let shell { try shell.write(to: dir.appendingPathComponent("script-\(n)"), atomically: true, encoding: .utf8) }
    }

    private func file(_ name: String) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
    }

    private func argv(_ n: Int) -> [String] {
        (file("argv-\(n)") ?? "").split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
    }

    /// The overlay file run `n` of dsh was given (`--patch <it>`). A run that never started has no arguments at
    /// all: that fails the test with what was recorded, where indexing into the arguments would crash the run.
    private func overlayArgument(ofRun n: Int) throws -> String {
        let arguments = argv(n)
        return try XCTUnwrap(arguments.count > 3 ? arguments[3] : nil,
                             "dsh was not launched for run \(n) with an overlay: its arguments were \(arguments)")
    }

    final class ScriptedInput: DshInput, @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String?]
        private var onInterrupt: (@Sendable () -> Void)?
        private(set) var runs = 0

        init(_ lines: [String?]) { self.lines = lines }

        func readLine() -> String? {
            lock.lock(); defer { lock.unlock() }
            return lines.isEmpty ? nil : lines.removeFirst()
        }
        func beginRun(onInterrupt: @escaping @Sendable () -> Void) {
            lock.lock(); defer { lock.unlock() }
            runs += 1
            self.onInterrupt = onInterrupt
        }
        func endRun() {
            lock.lock(); defer { lock.unlock() }
            onInterrupt = nil
        }
        /// The user presses Ctrl-C while a run is live.
        func interrupt() {
            lock.lock()
            let handler = onInterrupt
            lock.unlock()
            handler?()
        }
    }

    /// Ends the REPLs a test made once the test has run too long, so a run that never ends fails the test
    /// instead of hanging the job: `cleanup` stops its dsh and lets `run()` return.
    final class RunWatchdog: @unchecked Sendable {
        private let lock = NSLock()
        private var repls: [DshREPL] = []
        private var fired = false
        private let timer: DispatchSourceTimer

        init(after seconds: TimeInterval) {
            timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + seconds)
            timer.setEventHandler { [weak self] in self?.fire() }
            timer.resume()
        }

        func watch(_ repl: DshREPL) {
            lock.lock(); defer { lock.unlock() }
            repls.append(repl)
        }

        private func fire() {
            lock.lock()
            fired = true
            let all = repls
            lock.unlock()
            for repl in all { repl.cleanup(grace: 0.5) }
        }

        /// Stops the timer; whether it had already stopped the runs.
        func disarm() -> Bool {
            timer.cancel()
            lock.lock(); defer { lock.unlock() }
            return fired
        }
    }

    final class Output: @unchecked Sendable {
        private let lock = NSLock()
        private var text = ""
        func write(_ chunk: String) { lock.lock(); text += chunk; lock.unlock() }
        var all: String { lock.lock(); defer { lock.unlock() }; return text }
    }

    private func make(
        _ options: DshCommand.Options = DshCommand.Options(resume: nil, model: nil, prompt: nil),
        input: DshInput, output: Output,
        environment: [String: String] = [:], mcpCommand: String? = nil, sessionFile: URL? = nil,
        dsh: String? = nil
    ) -> DshREPL {
        var env = environment
        env["FAKE_DSH_DIR"] = dir.path
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        let repl = DshREPL(
            options: options,
            settings: DshREPL.Settings(
                dshPath: dsh ?? dir.appendingPathComponent("dsh").path, directory: dir.path, environment: env,
                mcpCommand: mcpCommand, overlayDirectory: overlays, sessionFile: sessionFile),
            input: input, output: { output.write($0) })
        watchdog.watch(repl)
        return repl
    }

    private let firstSession = "session-9206fe77-3688-4dcf-a6c5-7a67abfd6eae"

    // MARK: - A conversation

    func testTheFirstRunHasNoSessionIdAndTheSecondContinuesIt() throws {
        try script(run: 1, fixture: "first-run")
        try script(run: 2, fixture: "resume-run")
        let output = Output()
        let status = make(input: ScriptedInput(["say pong", "and again", nil]), output: output).run()
        XCTAssertEqual(status, 0)

        let first = argv(1)
        let overlay = try overlayArgument(ofRun: 1)
        XCTAssertTrue(overlay.hasPrefix(overlays.path) && overlay.hasSuffix(".yml"), "\(first)")
        XCTAssertEqual(first, ["--profile", "headless", "--patch", overlay, "--json", "-"], "no --session-id on the first run")
        XCTAssertEqual(file("stdin-1"), "say pong", "the task goes in on standard input")
        XCTAssertTrue(file("cwd-1")?.hasSuffix("/\(dir.lastPathComponent)\n") == true, "runs in the REPL's folder")

        XCTAssertEqual(argv(2), ["--profile", "headless", "--patch", overlay, "--json", "--session-id", firstSession, "-"],
                       "--patch is a launcher flag: it comes before the app's flags")
        XCTAssertEqual(file("stdin-2"), "and again")

        XCTAssertTrue(output.all.contains(
            "dsh working… (Ctrl-C stops the run)\ndsh session \(firstSession)\n  pong\n· tokens 8985 in, 2 out\ndsh> "), output.all)
        XCTAssertEqual(output.all.components(separatedBy: "dsh session \(firstSession)").count, 2, "the session is announced once")
        XCTAssertTrue(output.all.contains(#"{"name": "read", "arguments": {"file_path": "a.txt"}}"#))
        XCTAssertTrue(output.all.hasPrefix("dsh · nvidia/nemotron-3.5-super-vl:free · Ctrl-D exits\ndsh> "), output.all)
    }

    func testTheOverlayIsWrittenOncePerSessionAndRemovedOnExit() throws {
        try script(run: 1, fixture: "first-run")
        try script(run: 2, fixture: "resume-run")
        let output = Output()
        _ = make(DshCommand.Options(resume: nil, model: "nvidia/nemotron-3-ultra-550b-a55b:free", prompt: nil),
                 input: ScriptedInput(["a", "b", nil]), output: output).run()
        XCTAssertEqual(try overlayArgument(ofRun: 1), try overlayArgument(ofRun: 2), "one overlay file for the session")
        XCTAssertEqual(file("overlay-1"), try DshOverlay.yaml(model: "nvidia/nemotron-3-ultra-550b-a55b:free"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: overlays.path), [], "removed on exit")
        XCTAssertTrue(output.all.contains("dsh · nvidia/nemotron-3-ultra-550b-a55b:free"))
    }

    func testTheOverlayIsPrivateToItsOwner() throws {
        try script(run: 1, fixture: "first-run")
        _ = make(input: ScriptedInput(["a", nil]), output: Output()).run()
        XCTAssertEqual(file("mode-1"), "600\n")
    }

    func testLinkCsToolServerIsInTheOverlayInsideALinkCSession() throws {
        try script(run: 1, fixture: "first-run")
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output,
                 environment: ["LINKC_SESSION": "S-1"], mcpCommand: "/Users/someone/.local/bin/linkc-mcp").run()
        let overlay = try XCTUnwrap(file("overlay-1"))
        XCTAssertTrue(overlay.contains(#"command: "/Users/someone/.local/bin/linkc-mcp""#), overlay)
        XCTAssertTrue(overlay.contains(#"LINKC_SESSION: "S-1""#), overlay)
        XCTAssertTrue(overlay.contains(#"LINKC_AGENT: "dsh""#), overlay)
    }

    func testNoToolServerOutsideALinkCSession() throws {
        try script(run: 1, fixture: "first-run")
        _ = make(input: ScriptedInput(["a", nil]), output: Output(), mcpCommand: "/x/linkc-mcp").run()
        XCTAssertFalse(try XCTUnwrap(file("overlay-1")).contains("insert"))
    }

    func testBlankLinesAreNotRuns() throws {
        try script(run: 1, fixture: "first-run")
        let output = Output()
        _ = make(input: ScriptedInput(["", "   ", "x", nil]), output: output).run()
        XCTAssertNil(file("argv-2"))
        XCTAssertEqual(file("stdin-1"), "x")
    }

    func testAPastedTaskKeepsItsNewlines() throws {
        try script(run: 1, fixture: "first-run")
        _ = make(input: ScriptedInput(["line one\nline two", nil]), output: Output()).run()
        XCTAssertEqual(file("stdin-1"), "line one\nline two")
    }

    // MARK: - Starting

    func testResumeContinuesTheSessionFromTheFirstRunAndAnnouncesIt() throws {
        try script(run: 1, fixture: "resume-run")
        let output = Output()
        _ = make(DshCommand.Options(resume: firstSession, model: nil, prompt: nil),
                 input: ScriptedInput(["more", nil]), output: output).run()
        let resumed = argv(1)
        XCTAssertEqual(resumed, ["--profile", "headless", "--patch", resumed.count > 3 ? resumed[3] : "", "--json", "--session-id", firstSession, "-"])
        XCTAssertTrue(output.all.contains("dsh session \(firstSession)\ndsh> "), "printed once at start: \(output.all)")
        XCTAssertEqual(output.all.components(separatedBy: "dsh session \(firstSession)").count, 2)
    }

    func testPromptRunsAFirstTaskBeforeTheFirstPrompt() throws {
        try script(run: 1, fixture: "first-run")
        let output = Output()
        _ = make(DshCommand.Options(resume: nil, model: nil, prompt: "do the thing"),
                 input: ScriptedInput([nil]), output: output).run()
        XCTAssertEqual(file("stdin-1"), "do the thing")
        XCTAssertTrue(output.all.contains("dsh> do the thing\ndsh working…"), output.all)
        XCTAssertTrue(output.all.hasSuffix("· tokens 8985 in, 2 out\ndsh> \n"), output.all)
    }

    func testAModelThatIsNotFreeStopsBeforeAnythingRuns() throws {
        let output = Output()
        let status = make(DshCommand.Options(resume: nil, model: "deepseek/deepseek-v4", prompt: nil),
                          input: ScriptedInput(["x"]), output: output).run()
        XCTAssertEqual(status, 1)
        XCTAssertEqual(output.all, "dsh error MODEL: deepseek/deepseek-v4 is not a free DeepSeek model\n")
        XCTAssertNil(file("argv-1"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: overlays.path), [])
    }

    func testTheSessionIdIsWrittenWhereLinkCReadsIt() throws {
        try script(run: 1, fixture: "first-run")
        let record = dir.appendingPathComponent("dsh-session-id")
        _ = make(input: ScriptedInput(["a", nil]), output: Output(), sessionFile: record).run()
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), firstSession)
    }

    func testAResumedSessionIsWrittenAtStart() throws {
        let record = dir.appendingPathComponent("dsh-session-id")
        _ = make(DshCommand.Options(resume: "session-x", model: nil, prompt: nil),
                 input: ScriptedInput([nil]), output: Output(), sessionFile: record).run()
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), "session-x")
    }

    func testASessionFileThatCannotBeWrittenIsSaidSo() throws {
        try script(run: 1, fixture: "first-run")
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output,
                 sessionFile: dir.appendingPathComponent("no-such-folder/id")).run()
        XCTAssertTrue(output.all.contains("dsh: could not save the session id for linkC"), output.all)
    }

    // MARK: - Errors

    func testAnErrorRunPrintsItsMarkerOnceAndReturnsToThePrompt() throws {
        try script(run: 1, fixture: "error-missing-credential",
                   stderr: try XCTUnwrap(String(contentsOf: XCTUnwrap(Bundle.module.url(forResource: "dsh-error-missing-credential", withExtension: "stderr")))),
                   exit: 1)
        let output = Output()
        XCTAssertEqual(make(input: ScriptedInput(["a", nil]), output: output).run(), 0)
        let errors = output.all.split(separator: "\n").filter { $0.hasPrefix("dsh error ") }
        let error = try XCTUnwrap(errors.first, "dsh printed no error marker: \(output.all)")
        XCTAssertEqual(errors.count, 1, output.all)
        XCTAssertTrue(error.hasPrefix("dsh error MISSING_CREDENTIAL: "), String(error))
        XCTAssertTrue(output.all.hasSuffix("\ndsh> \n"))
    }

    /// A `dsh` that leads to linkC's app is never run: the run fails with a launch error instead.
    func testADshThatLeadsToLinkCsAppIsNotRun() throws {
        let app = try FakeLinkCApp(in: dir)
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output, dsh: try app.caseFoldingLink(in: dir, named: "dsh")).run()
        XCTAssertTrue(output.all.contains("dsh error LAUNCH: "), output.all)
        XCTAssertFalse(app.wasStarted)
    }

    func testARateLimitRunIsTheLimitMarker() throws {
        try script(run: 1, fixture: "synthesized-error-rate-limit", exit: 1)
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output).run()
        XCTAssertTrue(output.all.contains("\ndsh error RATE_LIMIT: llm-pi-ai: 429 Too Many Requests"), output.all)
    }

    func testARunThatDiedBeforeAnyEventLeavesItsStandardErrorAsTheError() throws {
        try script(run: 1, stderr: "dsh: NO_ADAPTER: no adapter registered\n", exit: 1)
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output).run()
        XCTAssertTrue(output.all.contains("\ndsh error NO_ADAPTER: no adapter registered\n"), output.all)
    }

    func testARunThatCrashedWithTextOnStandardErrorSaysItsStatusAndTheLastLine() throws {
        try script(run: 1, stderr: "[jobs-mcp] ready\nkaboom\n  at x.js:1\n\n", exit: 3)
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output).run()
        XCTAssertTrue(output.all.contains("\ndsh error EXIT_3: at x.js:1\n"), output.all)
        XCTAssertFalse(output.all.contains("jobs-mcp"), "the rest of standard error is not printed: \(output.all)")
        XCTAssertFalse(output.all.contains("kaboom"), output.all)
    }

    func testARunThatCrashedWithNoStandardErrorSaysOnlyItsStatus() throws {
        try script(run: 1, exit: 1)
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output).run()
        XCTAssertTrue(output.all.contains("\ndsh error EXIT_1: dsh exited with status 1\n"), output.all)
    }

    /// The real failure of a wrong argv order: dsh's launcher answers with an `error` event and exits 1.
    func testATopLevelErrorEventIsShownNotTheBareExitStatus() throws {
        try script(run: 1, fixture: "error-unknown-option", stderr: "[jobs-mcp] ready\n", exit: 1)
        let output = Output()
        XCTAssertEqual(make(input: ScriptedInput(["a", nil]), output: output).run(), 0)
        let errors = output.all.split(separator: "\n").filter { $0.hasPrefix("dsh error ") }
        XCTAssertEqual(errors, ["dsh error ERROR: unknown option '--patch'"], output.all)
        XCTAssertFalse(output.all.contains("EXIT_1"), output.all)
    }

    func testTheLastCodedStandardErrorLineWinsOverChatterAfterIt() throws {
        try script(run: 1, stderr: "[jobs-mcp] ready\ndsh: TIMEOUT: llm-pi-ai: timed out\n[jobs-mcp] stopped\n", exit: 1)
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output).run()
        XCTAssertTrue(output.all.contains("\ndsh error TIMEOUT: llm-pi-ai: timed out\n"), output.all)
        XCTAssertFalse(output.all.contains("jobs-mcp"), output.all)
    }

    func testARunThatEndedWithNoResultSaysSo() throws {
        let output = Output()
        _ = make(input: ScriptedInput(["a", nil]), output: output).run()
        XCTAssertTrue(output.all.contains("\ndsh error NO_RESULT: dsh finished without a result\n"), output.all)
    }

    func testADshThatCannotBeStartedIsSaidSoAndTheREPLGoesOn() throws {
        let output = Output()
        XCTAssertEqual(make(input: ScriptedInput(["a", "b", nil]), output: output, dsh: dir.appendingPathComponent("missing").path).run(), 0)
        XCTAssertEqual(output.all.components(separatedBy: "\ndsh error LAUNCH: could not run ").count, 3, output.all)
    }

    // MARK: - A session id a run did not confirm

    private func resumeOptions(_ id: String) -> DshCommand.Options {
        DshCommand.Options(resume: id, model: nil, prompt: nil)
    }

    private func sessionArguments(_ n: Int) -> [String] {
        let all = argv(n)
        guard let index = all.firstIndex(of: "--session-id") else { return [] }
        return Array(all[index...].prefix(2))
    }

    func testAResumeThatFailsBeforeAnySessionEventDropsTheIdAndSaysSo() throws {
        try script(run: 1, fixture: "error-unknown-option", exit: 1)
        try script(run: 2, fixture: "first-run")
        let record = dir.appendingPathComponent("dsh-session-id")
        let output = Output()
        _ = make(resumeOptions("session-gone"), input: ScriptedInput(["a", "b", nil]), output: output, sessionFile: record).run()

        XCTAssertEqual(sessionArguments(1), ["--session-id", "session-gone"])
        XCTAssertEqual(sessionArguments(2), [], "the next message starts a new session")
        XCTAssertTrue(output.all.contains("\ndsh: session session-gone could not be continued; the next message starts a new session\n"), output.all)
        XCTAssertTrue(output.all.contains("dsh error ERROR: unknown option '--patch'"), "the error itself is still shown: \(output.all)")
        XCTAssertEqual(try String(contentsOf: record, encoding: .utf8), firstSession, "linkC reads the new session, not the dropped one")
    }

    func testTheDroppedIdIsNotLeftWhereLinkCReadsIt() throws {
        try script(run: 1, fixture: "error-unknown-option", exit: 1)
        let record = dir.appendingPathComponent("dsh-session-id")
        _ = make(resumeOptions("session-gone"), input: ScriptedInput(["a", nil]), output: Output(), sessionFile: record).run()
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path), "the saved id is removed with it")
    }

    func testAnUnknownSessionErrorOnStandardErrorAloneDropsTheId() throws {
        try script(run: 1, stderr: "dsh: ERROR: session \"session-gone\" does not exist; omit --session-id to start a new Session\n", exit: 1)
        try script(run: 2, fixture: "first-run")
        let output = Output()
        _ = make(resumeOptions("session-gone"), input: ScriptedInput(["a", "b", nil]), output: output).run()
        XCTAssertEqual(sessionArguments(2), [])
        XCTAssertTrue(output.all.contains("dsh: session session-gone could not be continued"), output.all)
    }

    /// An error that names an unknown session drops the id even when a session event came first.
    func testAnUnknownSessionErrorAfterASessionEventDropsTheId() throws {
        try script(run: 1, shell: """
            echo '{"type":"session","sessionId":"session-gone","cwd":"/x"}'
            echo '{"type":"error","message":"session \\"session-gone\\" does not exist; omit --session-id to start a new Session"}'
            exit 1
            """)
        try script(run: 2, fixture: "first-run")
        let output = Output()
        _ = make(resumeOptions("session-gone"), input: ScriptedInput(["a", "b", nil]), output: output).run()
        XCTAssertEqual(sessionArguments(1), ["--session-id", "session-gone"])
        XCTAssertEqual(sessionArguments(2), [])
        XCTAssertTrue(output.all.contains("dsh: session session-gone could not be continued"), output.all)
    }

    func testAResumeThatAnEventConfirmedIsKeptWhateverHappensNext() throws {
        let id = "session-00000000-0000-4000-8000-000000000001"
        try script(run: 1, fixture: "synthesized-error-rate-limit", exit: 1)
        try script(run: 2, fixture: "synthesized-error-rate-limit", exit: 1)
        let output = Output()
        _ = make(resumeOptions(id), input: ScriptedInput(["a", "b", nil]), output: output).run()
        XCTAssertEqual(sessionArguments(1), ["--session-id", id])
        XCTAssertEqual(sessionArguments(2), ["--session-id", id], "a rate limit says nothing against the session")
        XCTAssertFalse(output.all.contains("could not be continued"), output.all)
    }

    func testASessionThatContinuedIsKept() throws {
        try script(run: 1, fixture: "resume-run")
        try script(run: 2, fixture: "resume-run")
        let output = Output()
        _ = make(resumeOptions(firstSession), input: ScriptedInput(["a", "b", nil]), output: output).run()
        XCTAssertEqual(sessionArguments(2), ["--session-id", firstSession])
        XCTAssertFalse(output.all.contains("could not be continued"), output.all)
    }

    func testAFirstRunThatFailsAfterItsSessionEventKeepsThatSession() throws {
        try script(run: 1, fixture: "synthesized-error-rate-limit", exit: 1)
        try script(run: 2, fixture: "first-run")
        _ = make(input: ScriptedInput(["a", "b", nil]), output: Output()).run()
        XCTAssertEqual(sessionArguments(2), ["--session-id", "session-00000000-0000-4000-8000-000000000001"])
    }

    func testAFirstRunThatFailsBeforeAnySessionEventHasNoIdToDrop() throws {
        try script(run: 1, fixture: "error-unknown-option", exit: 1)
        try script(run: 2, fixture: "first-run")
        let output = Output()
        _ = make(input: ScriptedInput(["a", "b", nil]), output: output).run()
        XCTAssertEqual(sessionArguments(2), [])
        XCTAssertFalse(output.all.contains("could not be continued"), output.all)
    }

    /// Ctrl-C before dsh has said anything proves nothing against the session.
    func testStoppingAResumedRunBeforeItsSessionEventKeepsTheId() throws {
        // The trap is what ends this script. Without one, a shell whose next `sleep` is only being started when
        // SIGINT arrives does not stop: it lets the signal go when that child ends normally, and the run never ends.
        try script(run: 1, shell: """
            trap 'exit 130' INT
            : > "$dir/started"
            while true; do sleep 0.05; done
            """)
        try script(run: 2, fixture: "resume-run")
        let input = ScriptedInput(["long task", "next", nil])
        let output = Output()
        let repl = make(resumeOptions(firstSession), input: input, output: output)
        let started = dir.appendingPathComponent("started")
        Thread.detachNewThread {
            let deadline = Date().addingTimeInterval(10)
            while !FileManager.default.fileExists(atPath: started.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            input.interrupt()
        }
        _ = repl.run()
        XCTAssertEqual(sessionArguments(2), ["--session-id", firstSession])
        XCTAssertFalse(output.all.contains("could not be continued"), output.all)
    }

    // MARK: - SIGHUP and SIGTERM

    /// Runs the REPL on its own thread, as the process does, with `input` feeding it; returns once dsh has started.
    private func startRun(_ input: ScriptedInput, output: Output) throws -> (repl: DshREPL, finished: XCTestExpectation) {
        let repl = make(input: input, output: output)
        let finished = expectation(description: "the REPL returned")
        Thread.detachNewThread {
            _ = repl.run()
            finished.fulfill()
        }
        let started = dir.appendingPathComponent("started")
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: started.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        _ = try XCTUnwrap(file("started"), "dsh did not start")
        return (repl, finished)
    }

    private func isGone(pidFile: String) throws -> Bool {
        let pid = try XCTUnwrap(Int32(try XCTUnwrap(file(pidFile)).trimmingCharacters(in: .whitespacesAndNewlines)))
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    func testCleanupTerminatesTheLiveRunWaitsForItAndRemovesTheOverlay() throws {
        try script(run: 1, shell: """
            trap 'echo term > "$dir/got-term"; exit 0' TERM
            echo $$ > "$dir/pid"
            : > "$dir/started"
            while true; do sleep 0.05; done
            """)
        let input = ScriptedInput(["long task", "never run", nil])
        let output = Output()
        let (repl, finished) = try startRun(input, output: output)

        let began = Date()
        repl.cleanup(grace: 5)
        XCTAssertLessThan(Date().timeIntervalSince(began), 3, "a dsh that answers SIGTERM is not waited on for the whole grace")
        XCTAssertEqual(file("got-term"), "term\n", "dsh got SIGTERM")
        XCTAssertTrue(try isGone(pidFile: "pid"), "cleanup returns after dsh is gone")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: overlays.path), [], "the overlay is removed")
        XCTAssertTrue(repl.isClosing)

        wait(for: [finished], timeout: 10)
        XCTAssertNil(file("argv-2"), "nothing runs after cleanup")
        XCTAssertFalse(output.all.contains("SIGNAL_"), "the stop is ours, not an error: \(output.all)")
        XCTAssertFalse(output.all.contains("dsh error"), output.all)
    }

    func testCleanupKillsADshThatIgnoresSIGTERMAfterTheGrace() throws {
        try script(run: 1, shell: """
            trap '' TERM
            echo $$ > "$dir/pid"
            : > "$dir/started"
            while true; do sleep 0.05; done
            """)
        let output = Output()
        let (repl, finished) = try startRun(ScriptedInput(["long task", nil]), output: output)
        XCTAssertFalse(try isGone(pidFile: "pid"))

        let began = Date()
        repl.cleanup(grace: 0.4)
        let waited = Date().timeIntervalSince(began)
        XCTAssertGreaterThanOrEqual(waited, 0.4, "SIGTERM was given the whole grace")
        XCTAssertLessThan(waited, 4)
        XCTAssertTrue(try isGone(pidFile: "pid"), "then SIGKILL")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: overlays.path), [])
        wait(for: [finished], timeout: 10)
    }

    func testCleanupWithNoRunLiveOnlyRemovesTheOverlayAndIsRepeatable() throws {
        let repl = make(input: ScriptedInput([nil]), output: Output())
        repl.cleanup()
        repl.cleanup()
        XCTAssertTrue(repl.isClosing)
    }

    // MARK: - Ctrl-C

    func testCtrlCDuringARunStopsThatRunAndNotTheREPL() throws {
        try script(run: 1, shell: """
            trap 'echo int > "$dir/got-int"; exit 130' INT
            echo '{"type":"session","sessionId":"s-int","cwd":"/x"}'
            : > "$dir/started"
            while true; do sleep 0.05; done
            """)
        try script(run: 2, fixture: "resume-run")
        let input = ScriptedInput(["long task", "next", nil])
        let output = Output()
        let repl = make(input: input, output: output)
        let started = dir.appendingPathComponent("started")
        let presser = Thread {
            let deadline = Date().addingTimeInterval(10)
            while !FileManager.default.fileExists(atPath: started.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            input.interrupt()
        }
        presser.start()
        XCTAssertEqual(repl.run(), 0, "the REPL ended at Ctrl-D, not at Ctrl-C")
        XCTAssertEqual(file("got-int"), "int\n", "the run got SIGINT")
        XCTAssertTrue(output.all.contains("\ndsh stopped\ndsh> "), output.all)
        XCTAssertEqual(file("stdin-2"), "next", "the REPL went on to the next message")
        XCTAssertEqual(Array(argv(2).suffix(3)), ["--session-id", "s-int", "-"], "the stopped run's session carries on")
        XCTAssertFalse(output.all.contains("dsh error"), output.all)
    }

    /// SIGINT that the child dsh is waiting for ignores: dsh acts on it when that child is done, and the REPL waits.
    func testCtrlCEndsADshThatIsWaitingForAChildThatIgnoresIt() throws {
        try script(run: 1, shell: """
            trap 'exit 130' INT
            : > "$dir/started"
            while true; do (trap '' INT; sleep 0.3); done
            """)
        try script(run: 2, fixture: "resume-run")
        let input = ScriptedInput(["long task", "next", nil])
        let output = Output()
        let repl = make(input: input, output: output)
        let started = dir.appendingPathComponent("started")
        Thread.detachNewThread {
            let deadline = Date().addingTimeInterval(10)
            while !FileManager.default.fileExists(atPath: started.path), Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
            input.interrupt()
        }
        XCTAssertEqual(repl.run(), 0)
        XCTAssertTrue(output.all.contains("\ndsh stopped\ndsh> "), output.all)
        XCTAssertEqual(file("stdin-2"), "next", "the REPL went on to the next message")
    }

    func testCtrlCWithNoRunLiveDoesNothing() throws {
        let repl = make(input: ScriptedInput([nil]), output: Output())
        repl.interrupt()
    }
}
