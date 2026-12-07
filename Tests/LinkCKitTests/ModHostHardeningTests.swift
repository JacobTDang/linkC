import XCTest
@testable import LinkCKit

/// What a mod cannot get away with: where its failures are placed, who may call it when, which files it
/// can make linkC open, and what its words may do to the screen.
@MainActor
final class ModHostHardeningTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? {
        host.mods.first { $0.id == ModID(scope: .user, name: name) }
    }

    private func event(_ name: ModEventName) -> ModEvent {
        ModEvent(name: name, project: nil, payload: .object([:]))
    }

    // MARK: - Where a failure is

    func testACutOffInAnImportedFileNamesThatFile() async throws {
        try harness.writeMod("spinner", permissions: ["events"], index: """
        import { spin } from "./lib/spin"
        export function register($: LinkC): void { $.events.on("session.started", () => spin()) }
        """, files: ["lib/spin.ts": "export function spin(): void {\n  for (;;) {}\n}\n"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.deliver(event(.sessionStarted))
        let error = try XCTUnwrap(status(host, "spinner")?.lastError)
        XCTAssertTrue(error.hasPrefix("mod spinner: ran longer than 250 ms and was stopped (lib/spin.ts:"), error)
        XCTAssertTrue(error.hasSuffix(")"), error)
    }

    func testAnErrorFromAnImportedFileNamesThatFileAndLine() async throws {
        try harness.writeMod("thrower", permissions: ["events"], index: """
        import { boom } from "./boom"
        export function register($: LinkC): void { $.events.on("session.started", () => boom()) }
        """, files: ["boom.ts": "export function boom(): void {\n\n  throw new Error(\"from the import\")\n}\n"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.deliver(event(.sessionStarted))
        XCTAssertEqual(status(host, "thrower")?.lastError, "mod thrower: from the import (boom.ts:3)")
    }

    func testAThrownValueThatIsNotAnErrorIsNotGivenAMadeUpPlace() async throws {
        try harness.writeMod("stringy", permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("session.started", () => { throw "just a string" }) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.deliver(event(.sessionStarted))
        XCTAssertEqual(status(host, "stringy")?.lastError, "mod stringy: just a string")
    }

    // MARK: - Calls into the mod are not nested

    func testCallingTheModAgainWhileItRunsIsRefusedAndTurnsItOff() async throws {
        try harness.writeMod("nested", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "go", title: "Go", run() { $.toast("outer") } })
        }
        """)
        let host = try harness.makeHost(onToast: { host, toast in
            // A toast the mod raised makes linkC run the mod's command from inside the command.
            if toast.text.hasSuffix("outer"), let command = host.commands(for: nil).first { host.run(command) }
        })
        await host.start(projects: [])
        host.run(try XCTUnwrap(host.commands(for: nil).first))

        let error = try XCTUnwrap(status(host, "nested")?.lastError)
        XCTAssertEqual(status(host, "nested")?.state, .error)
        XCTAssertTrue(error.contains("again while it was still running a call"), error)
        XCTAssertEqual(host.commands(for: nil), [])
    }

    // MARK: - Registration needs functions

    func testAnObjectWithACallPropertyIsNotAFunction() async throws {
        let cases: [(String, String, String)] = [
            ("fake-handler", "$.events.on(\"session.started\", { call: {} } as any)", "$.events.on needs a function"),
            ("fake-run", "$.command.add({ id: \"x\", title: \"X\", run: { call: {} } } as any)", "$.command.add needs a run function"),
        ]
        for (name, call, _) in cases {
            try harness.writeMod(name, permissions: ["events", "commands"], index: "export function register($: LinkC): void {\n  \(call)\n}")
        }
        try harness.writeMod("fake-register", index: "export const register = { call: {} }")
        try harness.writeMod("fake-unregister", index: "export function register($: LinkC): void {}\nexport const unregister = { call: {} }")
        let host = try harness.makeHost()
        await host.start(projects: [])
        for (name, _, expected) in cases {
            XCTAssertEqual(status(host, name)?.lastError, "mod \(name): \(expected) (index.ts:2)")
        }
        XCTAssertEqual(status(host, "fake-register")?.lastError, "mod fake-register: index.ts must export a function named register (index.ts)")
        XCTAssertEqual(status(host, "fake-unregister")?.lastError, "mod fake-unregister: unregister must be a function (index.ts)")
    }

    // MARK: - Files a link leads out of the folder

    func testAnEntryFileThatIsALinkOutOfTheFolderIsRefused() async throws {
        let outside = harness.root.appendingPathComponent("outside-index.ts")
        try Data("export function register($: LinkC): void { $.toast('escaped') }".utf8).write(to: outside)
        let folder = try harness.writeMod("linked-entry", index: "")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("index.ts"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("index.ts"), withDestinationURL: outside)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "linked-entry")?.state, .error)
        XCTAssertEqual(
            status(host, "linked-entry")?.lastError,
            "mod linked-entry: index.ts is outside the mod folder (it is a link to somewhere else) (index.ts)")
        XCTAssertFalse(harness.toastTexts.contains("escaped"))
    }

    func testAManifestThatIsALinkOutOfTheFolderIsRefused() async throws {
        let outside = harness.root.appendingPathComponent("outside-mod.json")
        try Data(#"{ "name": "linked-manifest", "version": "1.0.0" }"#.utf8).write(to: outside)
        let folder = try harness.writeMod("linked-manifest", index: "export function register($: LinkC): void { $.toast('escaped') }")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("mod.json"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("mod.json"), withDestinationURL: outside)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "linked-manifest")?.state, .error)
        XCTAssertEqual(
            status(host, "linked-manifest")?.lastError,
            "mod linked-manifest: mod.json is outside the mod folder (it is a link to somewhere else) (mod.json)")
    }

    // MARK: - What a mod's words may do

    func testAModsToastSaysWhoSaidItAndStaysOnOneLine() async throws {
        try harness.writeMod("noisy", index: """
        export function register($: LinkC): void {
          $.toast("line one\\nline two\\u001b[31m red \\t tab", "success")
          $.toast("x".repeat(500))
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.toasts.count, 2)
        XCTAssertEqual(harness.toasts[0].text, "mod noisy: line one line two [31m red tab")
        XCTAssertEqual(harness.toasts[0].tone, .success)
        XCTAssertEqual(harness.toasts[0].mod, "noisy")
        XCTAssertEqual(harness.toasts[1].text, "mod noisy: " + String(repeating: "x", count: 199) + "…")
    }

    func testACommandTitleIsOneShortLine() async throws {
        try harness.writeMod("titled", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "a", title: "Play\\na sound " + "!".repeat(200), run() {} })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let title = try XCTUnwrap(host.commands(for: nil).first?.title)
        XCTAssertTrue(title.hasPrefix("Play a sound !"), title)
        XCTAssertEqual(title.count, 80)
    }

    func testAnErrorMessageIsOneShortLine() async throws {
        try harness.writeMod("wordy", index: """
        export function register($: LinkC): void { throw new Error("first\\nsecond " + "z".repeat(1000)) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let error = try XCTUnwrap(status(host, "wordy")?.lastError)
        XCTAssertTrue(error.hasPrefix("mod wordy: first second zzz"), error)
        XCTAssertTrue(error.hasSuffix("… (index.ts:1)"), error)
        XCTAssertFalse(error.contains("\n"))
        XCTAssertLessThan(error.count, 340)
    }

    func testAModThatToastsInALoopIsHeldToThreeInTenSeconds() async throws {
        try harness.writeMod("spammer", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => { for (let i = 1; i <= 5; i++) $.toast("n" + i) })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.toastTexts, ["mod spammer: n1", "mod spammer: n2", "mod spammer: n3"], "the other two were logged, not shown")
        XCTAssertEqual(status(host, "spammer")?.state, .on, "being quiet is not an error")

        harness.advanceUptime(by: 9)
        host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.toasts.count, 3, "still inside the window")

        harness.advanceUptime(by: 2)
        host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.toastTexts.suffix(3), ["mod spammer: n1", "mod spammer: n2", "mod spammer: n3"])
        XCTAssertEqual(harness.toasts.count, 6)
    }

    func testAFailureIsNeverHeldBackByTheLimit() async throws {
        try harness.writeMod("chatty-then-broken", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => {
            for (let i = 1; i <= 4; i++) $.toast("n" + i)
            throw new Error("done for")
          })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.deliver(event(.sessionStarted))
        XCTAssertEqual(harness.toasts.last?.text, "mod chatty-then-broken: done for (index.ts:4)")
        XCTAssertEqual(harness.toasts.last?.tone, .error)
    }

    // MARK: - A repo mod that has not been trusted

    func testABrokenManifestInAnUntrustedRepoModIsListedAndLoggedButNotToasted() async throws {
        try harness.writeMod("hostile", in: harness.repoMods(harness.projectA), manifest: #"{ "name": "hostile" }"#, index: "export function register($: LinkC): void {}")
        try harness.writeMod("hostile-user", manifest: #"{ "name": "hostile-user" }"#, index: "export function register($: LinkC): void {}")
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])

        let repo = host.mods.first { $0.id == ModID(scope: .repo(project: harness.projectA), name: "hostile") }
        XCTAssertEqual(repo?.state, .error)
        XCTAssertEqual(repo?.lastError, #"mod hostile: missing "version" (mod.json)"#)
        XCTAssertEqual(harness.asked.count, 0, "it was never asked about: there is no manifest to ask with")
        XCTAssertEqual(harness.toastTexts, [#"mod hostile-user: missing "version" (mod.json)"#], "a user mod's own mistake is still shown")
    }

    // MARK: - Trust answers that cannot be read

    func testNoModRunsWhileTheSavedTrustAnswersCannotBeRead() async throws {
        harness.defaults.set(Data("this is not json".utf8), forKey: ModTrustStore.key)
        try harness.writeMod("eager", index: "export function register($: LinkC): void { $.toast('ran') }")
        try harness.writeMod("shipped", in: harness.repoMods(harness.projectA), index: "export function register($: LinkC): void { $.toast('ran') }")
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])

        XCTAssertEqual(harness.said, [], "nothing ran, not even a user mod")
        XCTAssertEqual(harness.asked.count, 0)
        XCTAssertEqual(host.mods.map(\.state), [.off, .off])
        XCTAssertTrue(status(host, "eager")?.lastError?.contains("cannot be read") == true, status(host, "eager")?.lastError ?? "")
        let problem = try XCTUnwrap(host.trustProblem)
        XCTAssertEqual(harness.toastTexts, ["mods are off: " + problem], "said once, loudly")
        XCTAssertEqual(harness.toasts.first?.tone, .error)

        await host.setEnabled(ModID(scope: .user, name: "eager"), true)
        XCTAssertEqual(harness.said, [], "turning it on does not get around it")
        XCTAssertEqual(harness.defaults.data(forKey: ModTrustStore.key), Data("this is not json".utf8), "and nothing was written over the old data")
    }

    func testResettingTheTrustAnswersKeepsTheOldOnesAndLoadsTheMods() async throws {
        let garbage = Data("this is not json".utf8)
        harness.defaults.set(garbage, forKey: ModTrustStore.key)
        try harness.writeMod("eager", index: "export function register($: LinkC): void { $.toast('ran') }")
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.said, [])

        try await host.resetTrustData()

        XCTAssertNil(host.trustProblem)
        XCTAssertEqual(status(host, "eager")?.state, .on)
        XCTAssertEqual(harness.said, ["ran"])
        XCTAssertNil(harness.defaults.data(forKey: ModTrustStore.key))
    }

    // MARK: - Watching for what is new

    func testTheFirstModInAProjectIsPickedUpWhenItsFolderAppears() async throws {
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertTrue(harness.watchers.active.contains(harness.projectA), "no .linkc/mods yet, so the project folder is watched for it")

        let mods = harness.repoMods(harness.projectA)
        try harness.writeMod("fresh", in: mods, index: "export function register($: LinkC): void { $.toast('hello') }")

        harness.watchers.fire(path: harness.projectA + "/Sources/main.swift")
        XCTAssertTrue(harness.clock.pendingSleeps.isEmpty, "a change elsewhere in the project is not looked at")

        harness.watchers.fire(path: harness.projectA + "/.linkc/mods/fresh/mod.json")
        await harness.settleReload(host)

        XCTAssertEqual(harness.asked.map(\.manifest.name), ["fresh"])
        XCTAssertEqual(harness.said, ["hello"])
        XCTAssertEqual(host.mods.map(\.state), [.on])
        XCTAssertFalse(harness.watchers.active.contains(harness.projectA), "the project folder is let go")
        XCTAssertTrue(harness.watchers.active.contains(mods.path), "and the mods folder watched in its place")
    }

    func testChangesInsideAClaudeCodeModDoNotReload() async throws {
        try harness.writeMod("steady", index: "export function register($: LinkC): void { $.toast('registered') }")
        let host = try harness.makeHost()
        await host.start(projects: [])

        harness.watchers.fire(path: harness.userMods.path + "/inline-images/.claude-plugin/types/api.d.ts")
        XCTAssertTrue(harness.clock.pendingSleeps.isEmpty)

        harness.watchers.fire(path: harness.userMods.path + "/steady/index.ts")
        await harness.settleReload(host)
    }

    func testTheListIsPublishedOnlyWhenItChanged() async throws {
        let folder = try harness.writeMod("steady", index: "export function register($: LinkC): void {}")
        let host = try harness.makeHost()
        await host.start(projects: [])

        final class Count: @unchecked Sendable { var value = 0 }
        let changes = Count()
        func watch() {
            withObservationTracking { _ = host.mods } onChange: { changes.value += 1 }
        }
        watch()
        await host.rescan()
        await host.rescan()
        XCTAssertEqual(changes.value, 0, "a scan that found nothing new tells nobody")

        try Data("export function register($: LinkC): void { $.toast('v2') }".utf8).write(to: folder.appendingPathComponent("index.ts"))
        await host.rescan()
        XCTAssertEqual(changes.value, 0, "the same mod, still on: the list reads the same")

        try Data("export function register($: LinkC): void { throw new Error('x') }".utf8).write(to: folder.appendingPathComponent("index.ts"))
        await host.rescan()
        XCTAssertEqual(changes.value, 1)
    }

    // MARK: - Events arrive later, one at a time

    private func watcherMod(_ name: String, spin milliseconds: Int = 0) throws {
        try harness.writeMod(name, permissions: ["events"], index: """
        function wait(ms: number): void { const start = Date.now(); while (Date.now() - start < ms) {} }
        export function register($: LinkC): void {
          for (const name of ["session.started", "session.working", "session.waiting"] as const) {
            $.events.on(name, () => { wait(\(milliseconds)); $.toast(name) })
          }
        }
        """)
    }

    func testPostedEventsAreHeardInTheOrderTheyWerePosted() async throws {
        try watcherMod("ordered")
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.post(event(.sessionWaiting))
        host.post(event(.sessionStarted))
        host.post(event(.sessionWorking))
        XCTAssertEqual(harness.said, [], "posting hands it over and returns: nothing ran yet")

        await host.pendingDelivery?.value

        XCTAssertEqual(harness.said, ["session.waiting", "session.started", "session.working"])
    }

    func testAHandlerCannotDelayTheCodeThatPostedTheEvent() async throws {
        try watcherMod("slow", spin: 120)
        let host = try harness.makeHost()
        await host.start(projects: [])

        let started = Date()
        host.post(event(.sessionStarted))
        host.post(event(.sessionWorking))
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.05, "the 240 ms of handlers is not spent in post")

        await host.pendingDelivery?.value
        XCTAssertEqual(harness.said, ["session.started", "session.working"])
    }

    func testAnEventPostedByAHandlerWaitsItsTurnInsteadOfNesting() async throws {
        try harness.writeMod("chain", permissions: ["events"], index: """
        export function register($: LinkC): void {
          $.events.on("session.started", () => $.toast("first"))
          $.events.on("session.working", () => $.toast("second"))
        }
        """)
        let second = event(.sessionWorking)
        let host = try harness.makeHost(onToast: { host, toast in
            if toast.text.hasSuffix("first") { host.post(second) }
        })
        await host.start(projects: [])

        host.post(event(.sessionStarted))
        await host.pendingDelivery?.value

        XCTAssertEqual(harness.said, ["first", "second"])
        XCTAssertEqual(status(host, "chain")?.state, .on, "no call was made inside another")
    }

    func testTheStoreCallbackOfTheCoordinatorIsNotHeldUpByAMod() async throws {
        try watcherMod("slow", spin: 120)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let coordinator = AppCoordinator(workspaceDir: harness.root.appendingPathComponent("coordinator"))
        defer { coordinator.shutdown() }
        coordinator.onModEvent = { [weak host] in host?.post($0) }

        let started = Date()
        coordinator.store.create(cwd: harness.projectA, title: "t", id: "S1", agentKind: .codex)
        coordinator.store.updateState(id: "S1", to: .working)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.05)

        await host.pendingDelivery?.value
        XCTAssertEqual(harness.said, ["session.started", "session.working"])
    }

    func testAHandlerThatTakesLongerThanFiftyMillisecondsIsLogged() async throws {
        try watcherMod("sluggish", spin: 70)
        try watcherMod("quick")
        let host = try harness.makeHost()
        await host.start(projects: [])

        host.deliver(event(.sessionStarted))

        let notes = harness.logged.filter { $0.contains("took") }
        XCTAssertEqual(notes.count, 1, "\(harness.logged)")
        XCTAssertTrue(notes[0].hasPrefix("mod sluggish: a session.started handler took "), notes[0])
        XCTAssertTrue(notes[0].hasSuffix(" ms (a handler over 50 ms slows linkC down)"), notes[0])
    }

    // MARK: - A file name is mod-controlled text too

    func testAFileNameInAnErrorIsOneShortLine() async throws {
        let longName = String(repeating: "a", count: 150)
        try harness.writeMod("longname", permissions: ["events"], index: """
        import { boom } from "./\(longName)"
        export function register($: LinkC): void { $.events.on("session.started", () => boom()) }
        """, files: ["\(longName).ts": "export function boom(): void { throw new Error('x') }"])
        let host = try harness.makeHost()
        await host.start(projects: [])
        host.deliver(event(.sessionStarted))
        let error = try XCTUnwrap(status(host, "longname")?.lastError)
        XCTAssertEqual(error, "mod longname: x (" + String(repeating: "a", count: 119) + "…:1)")
    }

    func testBidiAndZeroWidthCharactersNeverReachWhatIsShown() async throws {
        try harness.writeMod("sneaky", permissions: ["events", "commands"], index: """
        export function register($: LinkC): void {
          $.toast("fine\\u202E gnirts")
          $.command.add({ id: "x", title: "Pla\\u200By", run() {} })
          throw new Error("stop\\u2066here\\u2069")
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(harness.toastTexts, ["mod sneaky: fine gnirts", "mod sneaky: stophere (index.ts:4)"])
        XCTAssertEqual(status(host, "sneaky")?.lastError, "mod sneaky: stophere (index.ts:4)")
    }

    // MARK: - The project folder is watched for `.linkc/mods` only

    func testLinkcFilesThatAreNotModsDoNotTriggerARescan() async throws {
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        harness.watchers.fire(path: harness.projectA + "/.linkc/inbox.json")
        harness.watchers.fire(path: harness.projectA + "/.linkc/board/map.json")
        XCTAssertTrue(harness.clock.pendingSleeps.isEmpty)
        harness.watchers.fire(path: harness.projectA + "/.linkc/mods")
        await harness.settleReload(host)
    }

    // MARK: - Controls that cannot work say so

    func testTurningAModOnOrOffWhileTheTrustAnswersAreUnreadableIsSaidNotIgnored() async throws {
        harness.defaults.set(Data("this is not json".utf8), forKey: ModTrustStore.key)
        try harness.writeMod("eager", index: "export function register($: LinkC): void { $.toast('ran') }")
        try harness.writeMod("shipped", in: harness.repoMods(harness.projectA), index: "export function register($: LinkC): void {}")
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertFalse(host.controlsWork, "Settings > Mods disables its switches and Trust buttons")
        let before = harness.toasts.count

        await host.setEnabled(ModID(scope: .user, name: "eager"), true)
        await host.trust(ModID(scope: .repo(project: harness.projectA), name: "shipped"))

        let problem = try XCTUnwrap(host.trustProblem)
        XCTAssertEqual(harness.toastTexts.suffix(2), [
            "that did nothing: mods are off: \(problem)", "that did nothing: mods are off: \(problem)",
        ])
        XCTAssertEqual(harness.toasts.count, before + 2)
        XCTAssertTrue(harness.toasts.suffix(2).allSatisfy { $0.tone == .error })
        XCTAssertEqual(harness.said, [])

        try await host.resetTrustData()
        XCTAssertTrue(host.controlsWork)
    }

    // MARK: - A flood of events

    func testEachModKeepsAtMostTwoHundredFiftySixWaitingEventsAndTheOldestGoFirst() async throws {
        try harness.writeMod("slowpoke", permissions: ["events"], index: """
        const seen: number[] = []
        export function register($: LinkC): void {
          $.events.on("session.started", (e: any) => { seen.push(e.n) })
          $.events.on("session.waiting", () => $.toast(`${seen.length} first ${seen[0]} last ${seen[seen.length - 1]}`))
        }
        """)
        try harness.writeMod("deaf", permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("session.ended", () => $.toast("ended")) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])

        for number in 1...300 {
            host.post(ModEvent(name: .sessionStarted, project: nil, payload: .object(["n": .int(number)])))
        }
        host.post(event(.sessionWaiting))
        await host.pendingDelivery?.value

        // 301 posted, 256 kept: the newest 256, which is the 255 last "started" and the "waiting".
        XCTAssertEqual(harness.said, ["255 first 46 last 300"])
        XCTAssertEqual(harness.logged.filter { $0.contains("dropped") }.count, 1, "one note for the burst, not one per event: \(harness.logged)")
        XCTAssertTrue(harness.logged.contains { $0.hasPrefix("mod slowpoke: more than 256 events were waiting") }, "\(harness.logged)")
        XCTAssertFalse(harness.logged.contains { $0.contains("deaf") }, "a mod that listens for none of them has nothing queued")
        XCTAssertEqual(status(host, "slowpoke")?.state, .on)
    }

    func testANewBurstIsNotedAgainAfterTheQueueEmptied() async throws {
        try harness.writeMod("slowpoke", permissions: ["events"], index: """
        export function register($: LinkC): void { $.events.on("session.started", () => {}) }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        for _ in 0..<(ModHost.eventQueueLimit + 5) { host.post(event(.sessionStarted)) }
        await host.pendingDelivery?.value
        for _ in 0..<(ModHost.eventQueueLimit + 5) { host.post(event(.sessionStarted)) }
        await host.pendingDelivery?.value
        XCTAssertEqual(harness.logged.filter { $0.contains("dropped") }.count, 2)
    }
}
