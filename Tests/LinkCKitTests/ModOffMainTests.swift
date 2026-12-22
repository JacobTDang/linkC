import XCTest
@testable import LinkCKit

/// Each mod runs on a thread of its own: linkC goes on while a mod's JavaScript runs, a mod does not wait for
/// another, and one that is turned off or reloaded in the middle of a call has no effect from then on.
@MainActor
final class ModOffMainTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func mod(_ name: String) -> ModID { ModID(scope: .user, name: name) }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? { host.mods.first { $0.name == name } }

    private func event(_ name: ModEventName, _ n: Int = 0) -> ModEvent {
        ModEvent(name: name, project: nil, payload: .object(["n": .int(n)]))
    }

    /// What the mod has saved, read from its file.
    private func stored(_ name: String, _ key: String) throws -> JSONValue? {
        try ModStore(file: ModStore.file(in: harness.storeDirectory, for: mod(name))).get(key)
    }

    /// A mod whose `session.started` handler saves "started", so a test knows it is running, then takes
    /// `milliseconds`, then runs `after`. `during` runs before it is slow.
    @discardableResult
    private func slowMod(
        _ name: String, _ milliseconds: Int, permissions: [String] = ["events"], during: String = "", after: String = "",
        register: String = "", unregister: String = ""
    ) throws -> URL {
        try harness.writeMod(name, permissions: permissions, index: """
        function wait(ms: number): void { const start = Date.now(); while (Date.now() - start < ms) {} }
        let api: LinkC
        export function register($: LinkC): void {
          api = $
          \(register)
          $.events.on("session.started", () => {
            \(during)
            $.store.set("started", true)
            wait(\(milliseconds))
            \(after)
          })
        }
        export function unregister(): void { \(unregister) }
        """)
    }

    private func waitUntilRunning(_ name: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        try await waitUntil("\(name)'s handler never began", file: file, line: line) { try self.stored(name, "started") != nil }
    }

    /// Looks again every few milliseconds of real time, for what another thread does.
    private func waitUntil(_ message: String, file: StaticString = #filePath, line: UInt = #line, _ condition: () throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(20)
        while try !condition() {
            guard Date() < deadline else { return XCTFail(message, file: file, line: line) }
            try await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: - linkC goes on

    func testLinkCGoesOnWhileAHandlerRuns() async throws {
        try slowMod("slow", 200, after: #"$.toast("done")"#)
        let host = try harness.makeHost()
        await host.start(projects: [])

        host.post(event(.sessionStarted))
        try await waitUntilRunning("slow")
        XCTAssertEqual(harness.said, [], "the main actor is here in the middle of the handler")
        try await waitUntil("it never ended") { !self.harness.said.isEmpty }
        XCTAssertEqual(harness.said, ["done"])
        XCTAssertEqual(status(host, "slow")?.state, .on, status(host, "slow")?.lastError ?? "")
    }

    func testAModDoesNotWaitForAnother() async throws {
        try slowMod("a-slow", 200, after: #"$.toast("slow is done")"#)
        try harness.writeMod("b-quick", permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("session.started", () => $.toast("quick is done")) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])

        host.post(event(.sessionStarted))
        try await waitUntil("not both") { self.harness.said.count == 2 }
        XCTAssertEqual(harness.said, ["quick is done", "slow is done"])
    }

    func testARunawayHandlerIsCutOffWithoutHoldingLinkC() async throws {
        try slowMod("runaway", 0, after: "for (;;) {}")
        try harness.writeMod("bystander", permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("session.working", () => $.toast("still here")) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])

        host.post(event(.sessionStarted))
        try await waitUntilRunning("runaway")
        XCTAssertEqual(status(host, "runaway")?.state, .on, "it is still running")
        host.post(event(.sessionWorking))
        try await waitUntil("it was never stopped") { self.status(host, "runaway")?.state == .error }
        let error = try XCTUnwrap(status(host, "runaway")?.lastError)
        XCTAssertTrue(error.hasPrefix("mod runaway: ran longer than 250 ms and was stopped (index.ts:"), error)
        try await waitUntil("the other mod was held up") { self.harness.said == ["still here"] }
    }

    func testTheTimeAModWaitsForLinkCIsNotItsOwn() async throws {
        try harness.writeMod("patient", permissions: ["sessions", "tab"], index: """
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Text({ text: String($.session.list().length) })])
        }
        """)
        let host = try harness.makeHost()
        // linkC is busy for longer than a mod may run, while a render waits for its answer.
        harness.onSessions = { usleep(400_000) }
        await host.start(projects: [])
        XCTAssertEqual(status(host, "patient")?.state, .on, status(host, "patient")?.lastError ?? "")
        XCTAssertEqual(harness.logged, [], "nor is it called slow")
    }

    // MARK: - A mod that goes in the middle of a call

    func testAModTurnedOffInTheMiddleOfAHandlerHasNoEffectFromThenOn() async throws {
        try slowMod("late", 150, during: #"$.toast("early")"#, after: #"$.toast("late"); $.store.set("late", true)"#,
                    unregister: #"api.toast("goodbye"); api.store.set("left", true)"#)
        let host = try harness.makeHost()
        await host.start(projects: [])

        host.post(event(.sessionStarted))
        host.post(event(.sessionStarted))
        try await waitUntilRunning("late")
        await host.setEnabled(mod("late"), false)

        XCTAssertEqual(harness.said, ["goodbye"], "the handler's words are dropped, and unregister still runs")
        XCTAssertNil(try stored("late", "late"))
        XCTAssertEqual(try stored("late", "left"), .bool(true))
        XCTAssertEqual(status(host, "late")?.state, .off)
        XCTAssertNil(status(host, "late")?.lastError, "being turned off is not an error")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(harness.said, ["goodbye"], "nor does the event that waited run")
    }

    func testAModReloadedInTheMiddleOfAHandlerStartsAfterTheOldOneEnded() async throws {
        let folder = try slowMod("live", 150, after: #"$.toast("old"); $.store.set("who", "old handler")"#,
                                 unregister: #"api.store.set("who", "old unregister")"#)
        let host = try harness.makeHost()
        await host.start(projects: [])

        host.post(event(.sessionStarted))
        try await waitUntilRunning("live")
        try Data("""
        export function register($: LinkC): void { $.toast("new, after " + $.store.get("who")) }
        """.utf8).write(to: folder.appendingPathComponent("index.ts"))
        await host.rescan()

        XCTAssertEqual(harness.said, ["new, after old unregister"])
        XCTAssertEqual(status(host, "live")?.state, .on, status(host, "live")?.lastError ?? "")
    }

    func testAModOfAProjectThatLeavesInTheMiddleOfAHandlerHasNoEffectFromThenOn() async throws {
        try harness.writeMod("guest", in: harness.repoMods(harness.projectA), permissions: ["events", "sessions:send"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => {
            $.store.set("started", true)
            const start = Date.now(); while (Date.now() - start < 150) {}
            try { $.session.send("S-1", "too late") } catch (e) {}
            $.toast("late")
          })
        }
        """)
        harness.sessions = [ModSessionSnapshot(id: "S-1", agent: "codex", title: "t", project: harness.projectA, state: .idle, since: "")]
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let store = ModStore.file(in: harness.storeDirectory, for: ModID(scope: .repo(project: harness.projectA), name: "guest"))

        host.post(ModEvent(name: .sessionStarted, project: harness.projectA, payload: .object([:])))
        try await waitUntil("it never began") { FileManager.default.fileExists(atPath: store.path) }
        await host.setProjects([])

        XCTAssertEqual(host.mods, [])
        XCTAssertEqual(harness.sent.count, 0, "a stopped mod reaches no session, even when it catches the error")
        XCTAssertEqual(harness.toastTexts, [])
    }

    func testQuittingWaitsForUnregisterAndAnswersItsQuestions() async throws {
        try slowMod("leaving", 100, permissions: ["events", "sessions"], after: #"$.toast("late")"#,
                    unregister: #"api.store.set("sessions", api.session.list().length); api.toast("bye")"#)
        harness.sessions = [ModSessionSnapshot(id: "S-1", agent: "codex", title: "t", project: "/p", state: .idle, since: "")]
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.post(event(.sessionStarted))
        try await waitUntilRunning("leaving")

        host.stop()

        // With no `await` since: the main thread waited, and answered `$.session.list()` while it did.
        XCTAssertEqual(try stored("leaving", "sessions"), .int(1))
        XCTAssertEqual(harness.said, ["bye"])
        XCTAssertEqual(host.mods, [])
    }

    func testTurningAModOffAndOnQuicklyLeavesOneRunOfIt() async throws {
        try slowMod("flicked", 100, after: #"$.toast("late")"#, register: #"$.toast("hello")"#, unregister: #"api.toast("bye")"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.post(event(.sessionStarted))
        try await waitUntilRunning("flicked")

        let id = mod("flicked")
        let off = Task { await host.setEnabled(id, false) }
        let on = Task { await host.setEnabled(id, true) }
        await off.value
        await on.value
        await host.idle()

        XCTAssertEqual(harness.said, ["hello", "bye", "hello"])
        XCTAssertEqual(status(host, "flicked")?.state, .on)
    }

    // MARK: - Order

    func testARenderSeesWhatTheHandlerBeforeItLeftAndEventsStayInOrder() async throws {
        try harness.writeMod("ledger", permissions: ["events", "tab"], index: """
        const seen: number[] = []
        export function register($: LinkC): void {
          $.tab.add("x", "T", () => [$.ui.Text({ text: seen.join(",") })])
          $.events.on("session.started", (e: any) => {
            const start = Date.now(); while (Date.now() - start < 5) {}
            seen.push(e.n); $.ui.refresh(); $.ui.refresh()
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        for n in 1...20 { host.post(event(.sessionStarted, n)) }
        await host.idle()
        XCTAssertEqual(host.surfaces.first?.elements, [.text((1...20).map(String.init).joined(separator: ","), tone: .primary, bold: false)])
    }

    func testACommandGoesBeforeTheEventsThatWait() async throws {
        try slowMod("busy", 60, permissions: ["events", "commands"], after: #"$.toast("event")"#,
                    register: #"$.command.add({ id: "go", title: "Go", run() { $.toast("command") } })"#)
        let host = try harness.makeHost()
        await host.start(projects: [])
        for _ in 0..<3 { host.post(event(.sessionStarted)) }
        try await waitUntilRunning("busy")
        host.run(try XCTUnwrap(host.commands(for: nil).first))
        await host.idle()
        XCTAssertEqual(harness.said, ["event", "command", "event"], "the fourth toast is held back: three in ten seconds")
    }

    func testAnEventPostedWhileAModStartsReachesIt() async throws {
        try harness.writeMod("starting", permissions: ["events", "sessions"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => $.toast("heard"))
          $.session.list()
        }
        """)
        let host = try harness.makeHost()
        // `register` asks for the sessions, so linkC's answer is a moment in the middle of it.
        harness.onSessions = { [event = event(.sessionStarted), other = event(.sessionEnded)] in host.post(event); host.post(other) }
        await host.start(projects: [])
        await host.idle()
        XCTAssertEqual(harness.said, ["heard"])
    }

    func testOneCallSeesOneStateOfTheSessions() async throws {
        try harness.writeMod("looker", permissions: ["sessions"], index: """
        export function register($: LinkC): void { $.toast([1, 2, 3].map(() => $.session.list().length).join(",")) }
        """)
        let host = try harness.makeHost()
        var asked = 0
        harness.onSessions = { [harness] in
            asked += 1
            harness!.sessions.append(ModSessionSnapshot(id: "S-\(asked)", agent: "codex", title: "t", project: "/p", state: .idle, since: ""))
        }
        await host.start(projects: [])
        XCTAssertEqual(harness.said, ["1,1,1"])
        XCTAssertEqual(asked, 1)
    }

    // MARK: - Bursts

    func testChangesThatComeWhileAWatchHandlerRunsAreOneMoreCall() async throws {
        try FileManager.default.createDirectory(atPath: harness.projectA + "/progress", withIntermediateDirectories: true)
        try harness.writeMod("follower", in: harness.repoMods(harness.projectA), permissions: ["fs:read", "sessions"], index: """
        let calls = 0
        export function register($: LinkC): void {
          $.fs.watch("progress", () => {
            calls++
            $.store.set("read", $.fs.read("progress/n.txt") + " in call " + calls)
            if (calls === 1) $.session.list()
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let store = ModStore.file(in: harness.storeDirectory, for: ModID(scope: .repo(project: harness.projectA), name: "follower"))
        let file = URL(fileURLWithPath: harness.projectA + "/progress/n.txt")
        // The first call asks for the sessions, so linkC's answer is a moment in the middle of it.
        harness.onSessions = { [harness] in
            for n in 2...10 {
                do { try Data("\(n)".utf8).write(to: file) } catch { XCTFail("\(error)") }
                harness!.watchers.fire(path: file.path)
            }
        }
        try Data("1".utf8).write(to: file)
        harness.watchers.fire(path: file.path)
        try await waitUntil("it never began") { FileManager.default.fileExists(atPath: store.path) }
        await harness.letTasksRun(host)
        XCTAssertEqual(try ModStore(file: store).get("read"), .string("10 in call 2"), "the last call began after the last change")
    }

    func testALoopOfSoundsDoesNotComeToTheMainThreadOneByOne() async throws {
        try harness.writeMod("noisy", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => { for (let i = 0; i < 2000; i++) { $.sound("Ping"); if (i === 1999) $.toast("last") } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        await host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.played.count, 3)
        XCTAssertEqual(harness.said, ["last"])
        XCTAssertLessThan(harness.logged.count, 12)
        XCTAssertTrue(harness.logged.contains("mod noisy: 1990 more messages or sounds in one call were held back"), "\(harness.logged)")
    }

    // MARK: - Reloading

    func testATabStaysUpWhileItsModReloadsAndAClickOnTheOldOneIsNotTakenForTheNew() async throws {
        func source(_ word: String) -> String {
            """
            export function register($: LinkC): void {
              $.session.list()
              $.tab.add("x", "T", () => [$.ui.Button({ title: "\(word)", onClick: () => $.toast("\(word)") })])
            }
            """
        }
        let folder = try harness.writeMod("live", permissions: ["tab", "sessions"], index: source("old"))
        let host = try harness.makeHost()
        await host.start(projects: [])
        let old = try XCTUnwrap(host.surfaces.first)
        guard case .button(_, let action, _, _) = old.elements[0] else { return XCTFail("no button") }

        try Data(source("new").utf8).write(to: folder.appendingPathComponent("index.ts"))
        var during: [ModSurface] = []
        harness.onSessions = { during = host.surfaces }
        await host.rescan()
        XCTAssertEqual(during, [old], "the tab is not gone while the new one is made")
        XCTAssertNotEqual(host.surfaces, [old])
        XCTAssertEqual(host.surfaces.count, 1)

        host.perform(action, in: old)
        await host.idle()
        XCTAssertEqual(harness.said, [], "the old button is not the new one")
        XCTAssertEqual(harness.logged.last, "mod live: a click on an element that has been drawn over was ignored")
    }

    // MARK: - The thread

    func testAModMayRecurseAsDeepAsOnTheMainThread() async throws {
        try harness.writeMod("deep", index: """
        function down(n: number): number { return n === 0 ? 0 : 1 + down(n - 1) }
        export function register($: LinkC): void { $.toast(String(down(12000))) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said, ["12000"], status(host, "deep")?.lastError ?? "")
    }
}
