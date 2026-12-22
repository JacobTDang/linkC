import XCTest
@testable import LinkCKit

/// The prompt bar bound to the project's orchestrator session: Enter sends the text there, and Tab goes on to
/// the router's picks for a new session.
@MainActor
final class PromptBarOrchestratorTests: XCTestCase {
    private static let implement = "Implement the login form and add unit tests"
    private static let orch = PromptBarTarget(sessionId: "O", title: "Release work", agent: .claude)
    private static let bound = PromptBarLine.target(orch)

    /// The app a fake bar runs in: the project on screen, its orchestrator, and what sending does.
    @MainActor
    private final class App {
        var folder: String? = "/work/one"
        var targets: [String: PromptBarTarget] = ["/work/one": PromptBarOrchestratorTests.orch]
        var outcome = DirectSend.sent
        /// Every attempt, sent or not.
        var attempts: [String] = []
        var launches: [PromptBarLaunch] = []
        var shown: [String] = []
    }

    private func makeBar(_ app: App, clock: ManualClock = ManualClock(), installed: [AgentKind] = [.codex, .opencode]) -> PromptBar {
        let services = PromptBar.Services(
            folder: { app.folder },
            settings: { .seededOnFlash },
            inputs: { _ in RouteInputs(isInstalled: { installed.contains($0) }, liveLimits: { _ in [] }, usageReaders: [:],
                                       agentsOpen: { ([], nil) }) },
            readLists: TestModelLists.none,
            listFolder: { _, _ in ["opencode/big-pickle"] },
            open: { launch in
                app.launches.append(launch)
                return "NEW"
            },
            target: { app.targets[$0] },
            send: { text, id in
                app.attempts.append("\(id): \(text)")
                return app.outcome
            })
        let bar = PromptBar(services: services, clock: clock, debounce: .milliseconds(250))
        bar.onSent = { app.shown.append($0) }
        return bar
    }

    private func picked(_ bar: PromptBar) -> AgentKind? {
        guard case .pick(let pick) = bar.line else { return nil }
        return pick.agent
    }

    private func waitUntil(file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) async {
        for _ in 0..<10_000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("the condition never held", file: file, line: line)
    }

    /// Lets the held text be tried once more.
    private func retry(_ app: App, _ clock: ManualClock) async {
        let before = app.attempts.count
        await waitUntil { !clock.pendingSleeps.isEmpty }
        clock.advance(by: PromptBar.holdInterval)
        await waitUntil { app.attempts.count > before }
    }

    // MARK: - Binding

    func testTheBarOpensBoundToTheProjectsOrchestrator() {
        let bar = makeBar(App())

        bar.opened()

        XCTAssertEqual(bar.line.text, "→ orch · Release work · Claude")
        XCTAssertTrue(bar.isBound)
    }

    /// Typing for the orchestrator routes nothing: the line stays on it.
    func testTypingKeepsTheTargetAndReadsNoPick() {
        let bar = makeBar(App())
        bar.opened()

        bar.text = Self.implement

        XCTAssertEqual(bar.line, Self.bound)
        XCTAssertNil(bar.previewWork)
    }

    func testWithNoOrchestratorTheBarOpensAsBefore() async {
        let app = App()
        app.targets = [:]
        let clock = ManualClock()
        let bar = makeBar(app, clock: clock)
        bar.opened()
        XCTAssertEqual(bar.line, .idle)
        XCTAssertFalse(bar.isBound)

        bar.text = Self.implement
        await waitUntil { !clock.pendingSleeps.isEmpty }
        clock.advance(by: .milliseconds(250))
        await bar.previewWork?.value
        await bar.submit()?.value

        XCTAssertEqual(app.launches.map(\.agent), [.codex])
        XCTAssertEqual(app.attempts, [])
    }

    /// What the last Enter said stays on the line when ⌘K comes again in a project with no orchestrator.
    func testOpeningAgainWithNoOrchestratorLeavesTheLineAlone() async {
        let app = App()
        app.targets = [:]
        let bar = makeBar(app)
        bar.text = Self.implement
        // The line showed no pick yet, so the first Enter shows it and the second opens it.
        await bar.submit()?.value
        await bar.submit()?.value
        let said = bar.line
        guard case .opened = said else { return XCTFail("expected an opened session, the line is \(said)") }

        bar.opened()

        XCTAssertEqual(bar.line, said)
    }

    /// The label goes on, or its session ends, while a prompt is being typed: the next key follows it.
    func testTypingFollowsTheLabel() {
        let app = App()
        app.targets = [:]
        let bar = makeBar(app)
        bar.text = "a"
        XCTAssertFalse(bar.isBound)

        app.targets = ["/work/one": Self.orch]
        bar.text = "ab"
        XCTAssertEqual(bar.line, Self.bound)

        app.targets = [:]
        bar.text = "abc"
        XCTAssertFalse(bar.isBound)
        XCTAssertEqual(bar.line, .idle)
        XCTAssertNotNil(bar.previewWork, "the router's pick is read again")
    }

    func testAProjectChangeFollowsTheProjectsOrchestrator() async {
        let app = App()
        let other = PromptBarTarget(sessionId: "P", title: "Docs", agent: .codex)
        app.targets["/work/two"] = other
        let bar = makeBar(app)
        bar.opened()
        bar.text = Self.implement

        app.folder = "/work/two"
        bar.projectChanged()
        XCTAssertEqual(bar.line, .target(other))

        app.folder = "/work/three"
        await bar.projectChanged()?.value
        XCTAssertFalse(bar.isBound)
        XCTAssertEqual(picked(bar), .codex)
    }

    func testAModCommandIsStillRunAndNeverSent() {
        let app = App()
        let bar = makeBar(app)
        bar.opened()

        bar.text = ">"
        bar.submit()

        XCTAssertFalse(bar.isBound)
        XCTAssertEqual(app.attempts, [])
        bar.text = ""
        XCTAssertEqual(bar.line, Self.bound)
    }

    // MARK: - The cycle

    func testTabGoesFromTheOrchestratorThroughThePicksAndBack() async {
        let bar = makeBar(App())
        bar.opened()
        bar.text = Self.implement

        await bar.cycleAgent()?.value
        XCTAssertEqual(picked(bar), .codex, "the router's own pick is one Tab away")
        XCTAssertFalse(bar.isBound)
        await bar.cycleAgent()?.value
        XCTAssertEqual(picked(bar), .opencode)
        await bar.cycleAgent()?.value
        XCTAssertEqual(bar.line, Self.bound)
        XCTAssertNil(bar.override)
    }

    func testShiftTabGoesTheOtherWay() async {
        let bar = makeBar(App())
        bar.opened()
        bar.text = Self.implement

        await bar.cycleAgent(backward: true)?.value
        XCTAssertEqual(picked(bar), .opencode)
        await bar.cycleAgent(backward: true)?.value
        XCTAssertEqual(picked(bar), .codex)
        XCTAssertNil(bar.override)
        await bar.cycleAgent(backward: true)?.value
        XCTAssertEqual(bar.line, Self.bound)
    }

    /// With no agent free for a new session, Tab says why and the next one is back on the orchestrator.
    func testTabComesBackWhenNoNewSessionCanOpen() async {
        let bar = makeBar(App(), installed: [])
        bar.opened()
        bar.text = Self.implement

        await bar.cycleAgent()?.value
        guard case .error = bar.line else { return XCTFail("expected the router's refusal, the line is \(bar.line)") }
        await bar.cycleAgent()?.value

        XCTAssertEqual(bar.line, Self.bound)
    }

    /// Tab before typing picks a new session for what is typed next, and Tab again goes back.
    func testTabOnAnEmptyBarChoosesANewSession() async {
        let clock = ManualClock()
        let bar = makeBar(App(), clock: clock)
        bar.opened()

        XCTAssertNotNil(bar.cycleAgent())
        XCTAssertFalse(bar.isBound)
        XCTAssertEqual(bar.line, .idle)
        XCTAssertNotNil(bar.cycleAgent())
        XCTAssertEqual(bar.line, Self.bound)

        bar.cycleAgent()
        bar.text = Self.implement
        await waitUntil { !clock.pendingSleeps.isEmpty }
        clock.advance(by: .milliseconds(250))
        await bar.previewWork?.value
        XCTAssertEqual(picked(bar), .codex)
    }

    /// Enter on a pick opens a session as before, and the bar is bound again for the next prompt.
    func testEnterOnAPickOpensANewSession() async {
        let app = App()
        let bar = makeBar(app)
        bar.opened()
        bar.text = Self.implement
        await bar.cycleAgent()?.value

        await bar.submit()?.value

        XCTAssertEqual(app.launches.map(\.agent), [.codex])
        XCTAssertEqual(app.attempts, [])
        bar.text = "next"
        XCTAssertEqual(bar.line, Self.bound)
    }

    // MARK: - Sending

    func testEnterSendsTheTextAndShowsTheSession() {
        let app = App()
        let bar = makeBar(app)
        bar.opened()
        bar.text = "  ship it \n"

        bar.submit()

        XCTAssertEqual(app.attempts, ["O: ship it"])
        XCTAssertEqual(app.launches, [])
        XCTAssertEqual(app.shown, ["O"])
        XCTAssertEqual(bar.text, "")
        XCTAssertEqual(bar.line, .opened("Sent to Release work · Claude"))
    }

    func testSendingWithoutSwitchingShowsNothing() {
        let app = App()
        let bar = makeBar(app)
        bar.opened()
        bar.text = "ship it"

        bar.submit(staying: true)

        XCTAssertEqual(app.attempts, ["O: ship it"])
        XCTAssertEqual(app.shown, [])
        XCTAssertEqual(bar.line, .opened("Sent to Release work · Claude"))
    }

    func testEnterOnAnEmptyBarSendsNothing() {
        let app = App()
        let bar = makeBar(app)
        bar.opened()

        bar.submit()

        XCTAssertEqual(app.attempts, [])
        XCTAssertEqual(bar.line, Self.bound)
    }

    // MARK: - Held

    func testATextTheSessionCannotTakeYetIsHeldAndSentWhenItCan() async {
        let app = App()
        app.outcome = .waiting("Claude is still starting")
        let clock = ManualClock()
        let bar = makeBar(app, clock: clock)
        bar.opened()
        bar.text = "ship it"

        let held = bar.submit()
        XCTAssertEqual(bar.line, .waiting("Claude is still starting — sends when it can, Esc stops it"))
        XCTAssertEqual(bar.text, "ship it", "the text stays while it waits")
        XCTAssertFalse(bar.isOpening)
        XCTAssertNil(bar.submit(), "a second Enter does not send it twice")
        await retry(app, clock)
        XCTAssertEqual(app.shown, [])

        app.outcome = .sent
        await retry(app, clock)
        await held?.value

        XCTAssertEqual(app.shown, ["O"])
        XCTAssertEqual(bar.text, "")
        XCTAssertEqual(bar.line, .opened("Sent to Release work · Claude"))
        XCTAssertTrue(clock.pendingSleeps.isEmpty, "nothing is tried again")
    }

    func testEscStopsAHeldTextAndKeepsIt() async {
        let app = App()
        app.outcome = .waiting("Claude is still starting")
        let clock = ManualClock()
        let bar = makeBar(app, clock: clock)
        bar.opened()
        bar.text = "ship it"
        let held = bar.submit()
        await waitUntil { !clock.pendingSleeps.isEmpty }

        bar.clear()
        await held?.value

        XCTAssertEqual(bar.text, "ship it")
        XCTAssertEqual(bar.line, Self.bound)
        XCTAssertEqual(app.attempts.count, 1)
        bar.clear()
        XCTAssertEqual(bar.text, "")
    }

    /// The text held is the text shown: editing it stops the wait, so what was typed before is never sent.
    func testEditingAHeldTextStopsIt() async {
        let app = App()
        app.outcome = .waiting("Claude is still starting")
        let clock = ManualClock()
        let bar = makeBar(app, clock: clock)
        bar.opened()
        bar.text = "ship it"
        let held = bar.submit()
        await waitUntil { !clock.pendingSleeps.isEmpty }

        bar.text = "ship it later"
        await held?.value

        XCTAssertEqual(app.attempts, ["O: ship it"])
        XCTAssertEqual(bar.line, Self.bound)
    }

    /// The session ends while the text waits for it: the line says so and the text stays.
    func testAHeldTextWhoseSessionEndsIsKept() async {
        let app = App()
        app.outcome = .waiting("Claude is still starting")
        let clock = ManualClock()
        let bar = makeBar(app, clock: clock)
        bar.opened()
        bar.text = "ship it"
        let held = bar.submit()

        app.outcome = .refused("that session has ended")
        await retry(app, clock)
        await held?.value

        XCTAssertEqual(bar.line, .error("Not sent: that session has ended"))
        XCTAssertEqual(bar.text, "ship it")
    }

    /// The user moved to another project while the text waited: it is sent, and the panel stays where they are.
    func testAHeldTextDoesNotPullTheUserBackFromAnotherProject() async {
        let app = App()
        app.outcome = .waiting("Claude is still starting")
        let clock = ManualClock()
        let bar = makeBar(app, clock: clock)
        bar.opened()
        bar.text = "ship it"
        let held = bar.submit()

        app.folder = "/work/two"
        bar.projectChanged()
        XCTAssertEqual(bar.line, .waiting("Claude is still starting — sends when it can, Esc stops it"))
        app.outcome = .sent
        await retry(app, clock)
        await held?.value

        XCTAssertEqual(app.attempts.last, "O: ship it")
        XCTAssertEqual(app.shown, [])
    }

    // MARK: - Refused

    func testARefusedTextIsKeptAndEnterTriesAgain() {
        let app = App()
        app.outcome = .refused("Claude's prompt holds a draft")
        let bar = makeBar(app)
        bar.opened()
        bar.text = "ship it"

        bar.submit()
        XCTAssertEqual(bar.line, .error("Not sent: Claude's prompt holds a draft"))
        XCTAssertEqual(bar.text, "ship it")
        XCTAssertEqual(app.shown, [])
        bar.opened()
        XCTAssertEqual(bar.line, .error("Not sent: Claude's prompt holds a draft"), "⌘K again keeps the reason")

        app.outcome = .sent
        bar.submit()
        XCTAssertEqual(app.attempts.count, 2)
        XCTAssertEqual(bar.text, "")
    }

    /// The bound session ended: Enter says so. The next Enter sends to no session the line has not named.
    func testAfterTheSessionEndedEnterShowsWhatIsNextBeforeUsingIt() async {
        let app = App()
        app.outcome = .refused("that session has ended")
        let bar = makeBar(app)
        bar.opened()
        bar.text = Self.implement
        bar.submit()
        let next = PromptBarTarget(sessionId: "N", title: "Next", agent: .codex)

        app.targets = ["/work/one": next]
        bar.submit()
        XCTAssertEqual(app.attempts.count, 1, "nothing goes to a session the line did not name")
        XCTAssertEqual(bar.line, .target(next))

        bar.submit()
        XCTAssertEqual(app.attempts.last, "N: \(Self.implement)")
        app.targets = [:]
        await bar.submit()?.value
        XCTAssertEqual(app.launches, [])
        XCTAssertEqual(picked(bar), .codex, "with no orchestrator left, the line shows the router's pick")
    }
}
