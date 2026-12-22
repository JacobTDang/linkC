import XCTest
@testable import LinkCKit

/// A launcher that records what it was asked to run and answers as the test says, holding runs when asked.
final class RecordingLauncher: ModProcessLauncher, @unchecked Sendable {
    struct Run: Equatable { let executable: String; let arguments: [String]; let folder: String; let path: String? }
    private let lock = NSLock()
    private var _runs: [Run] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var held = false
    var result = ModExecResult(code: 0, stdout: Data("out\n".utf8), stderr: Data())

    var runs: [Run] { lock.withLock { _runs } }
    var waitingCount: Int { lock.withLock { waiting.count } }
    func hold() { lock.withLock { held = true } }
    func release() {
        let all: [CheckedContinuation<Void, Never>] = lock.withLock { held = false; defer { waiting = [] }; return waiting }
        for continuation in all { continuation.resume() }
    }

    func run(_ executable: String, arguments: [String], in folder: URL, path: String?, limits: ModConnectorLimits) async throws -> ModExecResult {
        lock.withLock { _runs.append(Run(executable: executable, arguments: arguments, folder: folder.path, path: path)) }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let wait: Bool = lock.withLock { if held { waiting.append(continuation) }; return held }
            if !wait { continuation.resume() }
        }
        return result
    }
}

/// `$.exec(command, args)`: only the programs `mod.json` lists, found once and pinned, run with an argument array.
@MainActor
final class ModExecTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!
    nonisolated(unsafe) private var launcher: RecordingLauncher!
    nonisolated(unsafe) private var bin: URL!

    override func setUp() async throws {
        harness = try ModHostHarness()
        launcher = RecordingLauncher()
        harness.launcher = launcher
        bin = harness.root.appendingPathComponent("bin")
        try program("tool", in: bin)
        let path = "relative/bin::\(bin.path):/usr/bin:/bin"
        harness.loginPath = { path }
    }

    override func tearDown() async throws {
        launcher.release()
        harness.cleanUp()
    }

    @discardableResult
    private func program(_ name: String, in folder: URL, executable: Bool = true) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        try Data("#!/bin/sh\necho hi\n".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: file.path)
        return file
    }

    private func status(_ host: ModHost, _ name: String = "ops") -> ModStatus? { host.mods.first { $0.name == name } }

    private func stored(_ key: String, scope: ModScope = .user) throws -> JSONValue? {
        try ModStore(file: ModStore.file(in: harness.storeDirectory, for: ModID(scope: scope, name: "ops"))).get(key)
    }

    /// `exec` entries are JSON: a quoted command, or an object with its argument rules.
    private func write(_ body: String, exec: [String] = [#""tool""#], permissions: [String] = ["exec"], in directory: URL? = nil) throws {
        let list = exec.joined(separator: ", ")
        let asked = permissions.map { "\"\($0)\"" }.joined(separator: ", ")
        try harness.writeMod("ops", in: directory, manifest: #"{ "name": "ops", "version": "1.0.0", "permissions": [\#(asked)], "exec": [\#(list)] }"#,
                             index: "export function register($: LinkC): void {\n\(body)\n}\n")
    }

    private func start(_ projects: [String] = []) async throws -> ModHost {
        let host = try harness.makeHost()
        await host.start(projects: projects)
        return host
    }

    func testExecNeedsItsPermission() async throws {
        try harness.writeMod("ops", index: "export function register($: LinkC): void {\n  $.exec(\"tool\")\n}\n")
        let host = try await start()
        XCTAssertEqual(status(host)?.lastError, #"mod ops: permission "exec" not declared in mod.json (index.ts:2)"#)
    }

    func testOnlyAListedCommandRuns() async throws {
        try write(#"  try { $.exec("/bin/sh", ["-c", "id"]) } catch (e) { $.store.set("why", (e as Error).message) }"#)
        _ = try await start()
        XCTAssertEqual(try stored("why"), .string(#"$.exec: "/bin/sh" is not in mod.json's "exec" list"#))
        XCTAssertEqual(launcher.runs, [])
    }

    func testABareNameRunsFromThePathFoundOnTheLoginShellsPATH() async throws {
        try write(#"  $.exec("tool", ["--flag", "$(id); rm -rf ~"]).then((r) => $.store.set("result", r))"#)
        _ = try await start()
        await harness.settle { (try? self.stored("result")) != nil }
        XCTAssertEqual(try stored("result"), .object(["code": .int(0), "stdout": .string("out\n"), "stderr": .string("")]))
        XCTAssertEqual(launcher.runs, [RecordingLauncher.Run(
            executable: bin.appendingPathComponent("tool").path, arguments: ["--flag", "$(id); rm -rf ~"],
            folder: FileManager.default.homeDirectoryForCurrentUser.path, path: "relative/bin::\(bin.path):/usr/bin:/bin")])
    }

    func testARelativeOrEmptyPATHEntryIsNotSearched() async throws {
        let relative = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("relative/bin")
        defer { try? FileManager.default.removeItem(at: relative.deletingLastPathComponent()) }
        try program("only-here", in: relative)
        XCTAssertThrowsError(try ModCommandResolver.resolve(["only-here"], path: "relative/bin::/usr/bin")) { error in
            XCTAssertEqual((error as? ModFailure)?.message, #"exec command "only-here" is not on your login shell's PATH"#)
        }
    }

    func testAFileThatIsNotAProgramIsSkipped() throws {
        let other = harness.root.appendingPathComponent("bin2")
        try program("tool", in: other, executable: false)
        XCTAssertEqual(try ModCommandResolver.resolve(["tool"], path: "\(other.path):\(bin.path)"), ["tool": bin.appendingPathComponent("tool").path])
        XCTAssertThrowsError(try ModCommandResolver.resolve([other.appendingPathComponent("tool").path], path: ""))
        XCTAssertThrowsError(try ModCommandResolver.resolve([bin.path], path: ""), "a folder is not a program")
    }

    func testPinningFingerprintsEachProgramsBytes() throws {
        let tool = bin.appendingPathComponent("tool").path
        let pinned = try ModCommandResolver.pin(["tool": tool])
        XCTAssertEqual(pinned, ["tool": ModPinnedProgram(path: tool, digest: CryptoSHA.hex(try Data(contentsOf: URL(fileURLWithPath: tool))))])
    }

    func testAProgramThatCannotBeReadFailsTheMod() async throws {
        let tool = bin.appendingPathComponent("tool")
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: tool.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path) }
        try write(#"  $.exec("tool")"#)
        let host = try await start()
        XCTAssertEqual(status(host)?.state, .error)
        XCTAssertTrue(status(host)?.lastError?.hasPrefix(#"mod ops: exec command "tool" at \#(tool.path) could not be read: "#) == true,
                      status(host)?.lastError ?? "")
        XCTAssertEqual(launcher.runs, [])
    }

    func testAProgramWhoseBytesChangedAsksForTrustAgain() async throws {
        try write(#"  $.store.set("x", 1)"#, in: harness.repoMods(harness.projectA))
        let first = try await start([harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)
        first.stop()
        try Data("#!/bin/sh\necho changed\n".utf8).write(to: bin.appendingPathComponent("tool"))
        _ = try await start([harness.projectA])
        XCTAssertEqual(harness.asked.count, 2, "the same path with other bytes is not the program that was trusted")
    }

    func testAProgramChangedAfterTheModLoadedIsNotRun() async throws {
        try write(#"  $.command.add({ id: "go", title: "Go", run: () => { $.exec("tool").catch((e) => $.store.set("why", (e as Error).message)) } })"#,
                  permissions: ["exec", "commands"])
        let host = try await start()
        try Data("#!/bin/sh\necho changed\n".utf8).write(to: bin.appendingPathComponent("tool"))
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        await harness.settle { (try? self.stored("why")) != nil }
        XCTAssertEqual(try stored("why"), .string(
            "$.exec: \(bin.path)/tool changed since the mod loaded, so it was not run: turn the mod off and on to use the new one"))
        XCTAssertEqual(launcher.runs, [])
    }

    func testACommandThatIsNotThereFailsTheMod() async throws {
        try write(#"  $.exec("nope")"#, exec: [#""nope""#])
        let host = try await start()
        XCTAssertEqual(status(host)?.lastError, #"mod ops: exec command "nope" is not on your login shell's PATH (mod.json)"#)
        XCTAssertEqual(launcher.runs, [])
    }

    func testTheLoginShellIsAskedOnceForAllMods() async throws {
        try write(#"  $.store.set("x", 1)"#)
        try harness.writeMod("ops2", manifest: #"{ "name": "ops2", "version": "1", "permissions": ["exec"], "exec": ["tool"] }"#,
                             index: "export function register($: LinkC): void {}")
        let host = try await start()
        XCTAssertEqual(host.mods.map(\.state), [.on, .on])
        XCTAssertEqual(harness.loginPathReads, 1)
    }

    func testTheTrustPromptShowsThePinnedPathAndAnotherPathAsksAgain() async throws {
        try write(#"  $.store.set("x", 1)"#, in: harness.repoMods(harness.projectA))
        let first = try await start([harness.projectA])
        XCTAssertEqual(harness.asked.count, 1)
        XCTAssertEqual(harness.asked.first?.detail, "It can: run these programs: tool (\(bin.path)/tool) — any arguments.")
        first.stop()
        let again = try await start([harness.projectA])
        XCTAssertEqual(harness.asked.count, 1, "the same program needs no second answer")
        again.stop()
        let elsewhere = harness.root.appendingPathComponent("elsewhere")
        try program("tool", in: elsewhere)
        let path = "\(elsewhere.path):\(bin.path)"
        harness.loginPath = { path }
        _ = try await start([harness.projectA])
        XCTAssertEqual(harness.asked.count, 2)
        XCTAssertEqual(harness.asked.last?.detail, "It can: run these programs: tool (\(elsewhere.path)/tool) — any arguments.")
    }

    func testARepoModRunsInItsProject() async throws {
        try write(#"  $.exec("tool").then(() => $.store.set("ran", true))"#, in: harness.repoMods(harness.projectA))
        _ = try await start([harness.projectA])
        await harness.settle { (try? self.stored("ran", scope: .repo(project: self.harness.projectA))) == .bool(true) }
        XCTAssertEqual(launcher.runs.first?.folder, harness.projectA)
    }

    func testArgumentsMustBeStrings() async throws {
        try write(#"  try { $.exec("tool", ["a", 2]) } catch (e) { $.store.set("why", (e as Error).message) }"#)
        _ = try await start()
        XCTAssertEqual(try stored("why"), .string("$.exec needs its arguments as an array of strings"))
    }

    func testAtMostTwoProgramsRunAtOnce() async throws {
        launcher.hold()
        try write("""
          $.exec("tool"); $.exec("tool")
          try { $.exec("tool") } catch (e) { $.store.set("third", (e as Error).message) }
        """)
        _ = try await start()
        XCTAssertEqual(try stored("third"), .string("$.exec: a mod may have at most 2 programs at once"))
    }

    func testOnlyArgumentsARuleAllowsRun() async throws {
        try write("""
          for (const args of [["pr", "list", "--json=number"], ["auth", "token"], ["pr", "list"], ["extension", "install", "x/y"]]) {
            try { $.exec("tool", args) } catch (e) { $.store.set(args.join(" "), (e as Error).message) }
          }
        """, exec: [#"{ "command": "tool", "args": ["pr", "list", "*"] }"#])
        let host = try await start()
        XCTAssertEqual(status(host)?.state, .on, status(host)?.lastError ?? "")
        let refused = #"$.exec: mod.json's "exec" list does not allow "tool" with these arguments"#
        XCTAssertEqual(try stored("auth token"), .string(refused))
        XCTAssertEqual(try stored("pr list"), .string(refused))
        XCTAssertEqual(try stored("extension install x/y"), .string(refused))
        XCTAssertNil(try stored("pr list --json=number"))
        await harness.settle { self.launcher.runs.count == 1 }
        XCTAssertEqual(launcher.runs.map(\.arguments), [["pr", "list", "--json=number"]])
    }

    func testExecIsNotAllowedInARender() async throws {
        try write(#"  $.tab.add("t", "T", () => { $.exec("tool"); return [] })"#, permissions: ["exec", "tab"])
        let host = try await start()
        XCTAssertEqual(status(host)?.lastError, "mod ops: a render must be pure: $.exec is not allowed inside it (index.ts:2)")
        XCTAssertEqual(launcher.runs, [])
    }
}

/// The live launcher, with real programs: argv as given, no shell, killed at its limits or when cancelled.
final class LiveModProcessLauncherTests: XCTestCase {
    private let launcher = LiveModProcessLauncher()
    private let folder = FileManager.default.temporaryDirectory

    private func limits(timeout: TimeInterval = 10, output: Int = 1024 * 1024, grace: TimeInterval = 2) -> ModConnectorLimits {
        var limits = ModConnectorLimits()
        limits.execTimeout = timeout
        limits.execOutputLimit = output
        limits.execGrace = grace
        return limits
    }

    private func failure(_ executable: String, _ arguments: [String], limits: ModConnectorLimits) async -> String? {
        do {
            let result = try await launcher.run(executable, arguments: arguments, in: folder, path: nil, limits: limits)
            XCTFail("expected a failure, got code \(result.code)")
            return nil
        } catch {
            return (error as? ModFailure)?.message ?? "\(error)"
        }
    }

    func testArgumentsReachTheProgramAsGivenWithNoShell() async throws {
        let result = try await launcher.run("/bin/echo", arguments: ["$(id)", "; rm -rf ~", "*"], in: folder, path: nil, limits: limits())
        XCTAssertEqual(result, ModExecResult(code: 0, stdout: Data("$(id) ; rm -rf ~ *\n".utf8), stderr: Data()))
    }

    func testTheExitCodeAndStderrComeBack() async throws {
        let result = try await launcher.run("/bin/ls", arguments: ["/no/such/place"], in: folder, path: nil, limits: limits())
        XCTAssertNotEqual(result.code, 0)
        XCTAssertFalse(result.stderr.isEmpty)
    }

    func testItRunsInTheFolderWithThePATHGivenAndNoInput() async throws {
        let place = folder.appendingPathComponent("exec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: place, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: place) }
        try Data().write(to: place.appendingPathComponent("marker-file"))
        let listed = try await launcher.run("/bin/ls", arguments: [], in: place, path: nil, limits: limits())
        XCTAssertEqual(String(decoding: listed.stdout, as: UTF8.self), "marker-file\n")
        let env = try await launcher.run("/usr/bin/env", arguments: [], in: place, path: "/opt/x/bin:/usr/bin", limits: limits())
        XCTAssertTrue(String(decoding: env.stdout, as: UTF8.self).contains("PATH=/opt/x/bin:/usr/bin\n"))
        let input = try await launcher.run("/bin/cat", arguments: [], in: place, path: nil, limits: limits(timeout: 5))
        XCTAssertEqual(input.stdout, Data(), "stdin is /dev/null, so cat ends at once")
    }

    func testAProgramThatRunsTooLongIsKilled() async {
        let started = Date()
        let message = await failure("/bin/sleep", ["30"], limits: limits(timeout: 0.3))
        XCTAssertEqual(message, "sleep ran longer than 0.3 s, so it was killed")
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testTooMuchOutputKillsTheProgram() async {
        let message = await failure("/usr/bin/yes", [], limits: limits(output: 1000))
        XCTAssertEqual(message, "yes wrote more than 1000 bytes to stdout, so it was killed")
    }

    func testAProgramEndedByASignalSaysSo() async {
        let message = await failure("/bin/sh", ["-c", "kill -9 $$"], limits: limits())
        XCTAssertEqual(message, "sh was ended by signal 9")
    }

    func testCancellingKillsTheProgram() async {
        let (launcher, folder, limits) = (launcher, folder, limits())
        let started = Date()
        let task = Task { try await launcher.run("/bin/sleep", arguments: ["30"], in: folder, path: nil, limits: limits) }
        try? await Task.sleep(for: .milliseconds(200))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual((error as? ModFailure)?.message, "cancelled: the mod stopped, so /bin/sleep was killed")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
    }

    func testAProgramThatIgnoresSIGTERMIsStillKilledInTime() async {
        let started = Date()
        let message = await failure("/bin/sh", ["-c", "trap '' TERM; while :; do sleep 1; done"], limits: limits(timeout: 0.3, grace: 0.5))
        XCTAssertEqual(message, "sh ran longer than 0.3 s, so it was killed")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testSomethingThatLeftTheGroupAndHoldsTheOutputDoesNotHangTheCall() async {
        // The leader starts a program in a session of its own, which ignores SIGTERM and keeps stdout open, and
        // exits at once: no kill of the group reaches it.
        let script = #"perl -e 'use POSIX qw(setsid); $SIG{TERM} = "IGNORE"; setsid(); sleep 8' & exit 0"#
        let started = Date()
        let message = await failure("/bin/sh", ["-c", script], limits: limits(timeout: 5, grace: 0.4))
        XCTAssertEqual(message, "sh exited, but something it started kept its output open")
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "it settles within the grace, not when the holder exits")
    }

    func testTheProgramGetsOnlyTheAllowedEnvironment() async throws {
        setenv("LINKC_EXEC_TEST_SECRET", "s3cret", 1)
        defer { unsetenv("LINKC_EXEC_TEST_SECRET") }
        let result = try await launcher.run("/usr/bin/env", arguments: [], in: folder, path: "/opt/x/bin:/usr/bin", limits: limits())
        let lines = String(decoding: result.stdout, as: UTF8.self).split(separator: "\n").map(String.init)
        let names = Set(lines.compactMap { $0.split(separator: "=", maxSplits: 1).first.map(String.init) })
        let allowed: Set<String> = ["PATH", "HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "TERM"]
        XCTAssertEqual(names.filter { !allowed.contains($0) && !$0.hasPrefix("LC_") }, [], lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains("TERM=dumb"))
        XCTAssertTrue(lines.contains("PATH=/opt/x/bin:/usr/bin"))
    }

    func testTheEnvironmentKeepsOnlyItsAllowList() {
        let inherited = [
            "PATH": "/usr/bin", "HOME": "/Users/me", "USER": "me", "LOGNAME": "me", "SHELL": "/bin/zsh", "TMPDIR": "/tmp/x",
            "LANG": "en_US.UTF-8", "LC_ALL": "C", "LC_CTYPE": "UTF-8", "TERM": "xterm-256color", "GITHUB_TOKEN": "ghp_x",
            "DYLD_INSERT_LIBRARIES": "/tmp/evil.dylib", "SSH_AUTH_SOCK": "/tmp/agent", "LCX": "no", "OPENAI_API_KEY": "sk-x",
        ]
        XCTAssertEqual(LiveModProcessLauncher.environment(from: inherited, path: "/login/bin"), [
            "PATH": "/login/bin", "HOME": "/Users/me", "USER": "me", "LOGNAME": "me", "SHELL": "/bin/zsh", "TMPDIR": "/tmp/x",
            "LANG": "en_US.UTF-8", "LC_ALL": "C", "LC_CTYPE": "UTF-8", "TERM": "dumb",
        ])
        XCTAssertEqual(LiveModProcessLauncher.environment(from: ["PATH": "/usr/bin"], path: nil), ["PATH": "/usr/bin", "TERM": "dumb"])
    }

    func testTheLoginShellsAnswerIsReadAfterItsMarker() throws {
        XCTAssertEqual(try LoginShellPath.parse("welcome!\n\(LoginShellPath.marker)/opt/homebrew/bin:/usr/bin", shell: "/bin/zsh"),
                       "/opt/homebrew/bin:/usr/bin")
        XCTAssertThrowsError(try LoginShellPath.parse("no marker", shell: "/bin/zsh"))
    }
}
