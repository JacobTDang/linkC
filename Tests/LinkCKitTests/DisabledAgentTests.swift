import XCTest
import os
@testable import LinkCKit

/// A provider turned off in Settings > Providers: linkC never routes, delegates, hands off or opens to it.
final class DisabledAgentTests: XCTestCase {
    nonisolated(unsafe) private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-disabled-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func settings(off agents: AgentKind...) -> AgentModelSettings {
        var settings = AgentModelSettings.seeded
        for agent in agents { settings.setEnabled(false, for: agent) }
        return settings
    }

    // MARK: - The setting

    func testEveryAgentIsOnUntilTurnedOff() {
        XCTAssertEqual(AgentModelSettings.seeded.enabledPeers, AgentKind.peers)
        XCTAssertFalse(settings(off: .grok).isEnabled(.grok))
        XCTAssertTrue(settings(off: .grok).isEnabled(.cursor), "Grok runs on Cursor's CLI, but is turned off on its own")
    }

    func testTurningAnAgentBackOnKeepsItsModels() {
        var edited = settings(off: .grok)
        edited.setEnabled(true, for: .grok)
        XCTAssertEqual(edited, .seeded)
    }

    func testTheShellIsNotAProviderAndStaysOn() {
        XCTAssertTrue(settings(off: .shell).isEnabled(.shell))
    }

    func testADisabledAgentIsReadBackFromTheFile() {
        AgentModelStore(directory: dir).save(settings(off: .grok))
        XCTAssertEqual(AgentModelStore(directory: dir).load().enabledPeers, AgentKind.peers.filter { $0 != .grok })
    }

    func testTurningTheLastAgentBackOnIsSaved() {
        let store = AgentModelStore(directory: dir)
        store.save(settings(off: .grok))
        store.save(.seeded)
        XCTAssertTrue(store.load().isEnabled(.grok))
    }

    func testAnAgentANewerBuildTurnedOffIsKeptThroughASave() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{},"disabledAgents":["futureagent"]}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        var edited = store.load()
        edited.setEnabled(false, for: .grok)
        store.save(edited)
        let written = try String(contentsOfFile: store.path, encoding: .utf8)
        XCTAssertTrue(written.contains("futureagent") && written.contains("grok"), written)
    }

    func testAMalformedDisabledListIsNotOverwritten() throws {
        let store = AgentModelStore(directory: dir)
        try #"{"models":{},"disabledAgents":"grok"}"#.write(toFile: store.path, atomically: true, encoding: .utf8)
        guard case .failure = store.save(.seeded) else { return XCTFail("a file that cannot be read was overwritten") }
    }

    // MARK: - agy's default models

    func testAgyDefaultsToGeminiHydrogenOnEveryTier() {
        XCTAssertEqual(AgentModelSettings.seeded.model(for: .agy, tier: .light), "gemini-4-hydrogen-low")
        XCTAssertEqual(AgentModelSettings.seeded.model(for: .agy, tier: .standard), "gemini-4-hydrogen-medium")
        XCTAssertEqual(AgentModelSettings.seeded.model(for: .agy, tier: .deep), "gemini-4-hydrogen-high")
    }

    // MARK: - Routing

    private func gather(_ settings: AgentModelSettings, installed: [AgentKind]) throws -> RouteContext {
        let inputs = RouteInputs(isInstalled: { installed.contains($0) }, liveLimits: { _ in [] },
                                 usageReaders: [:], agentsOpen: { ([], nil) })
        let sources = TierModelSources(readLists: { [:] }, listFolder: { _ in [] })
        return try TaskRouting.gather(prompt: "Add a button", settings: settings, sources: sources, inputs: inputs)
    }

    func testRoutingLeavesOutADisabledAgent() throws {
        XCTAssertEqual(try gather(settings(off: .grok), installed: [.codex, .grok]).installed, [.codex])
    }

    func testRoutingWithEveryInstalledAgentOffSaysWhereToTurnOneOn() {
        XCTAssertThrowsError(try gather(settings(off: .grok), installed: [.grok])) {
            XCTAssertTrue($0.localizedDescription.contains("Settings > Providers"), $0.localizedDescription)
        }
    }

    func testPickingADisabledAgentByHandSaysItIsOff() throws {
        let off = settings(off: .grok)
        let context = try gather(off, installed: [.codex, .grok])
        XCTAssertEqual(TaskRouting.handPickRefusal(.grok, context: context, settings: off), off.disabledRefusal(for: .grok))
    }

    // MARK: - MCP tools

    private func call(_ tool: String, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let off = settings(off: .grok)
        let server = MCPServer(
            workspaceRoot: dir.path, inboxStore: InboxStore(workspaceRoot: dir.path),
            environment: ["LINKC_AGENT": "claude", "LINKC_SESSION": "S1"], ancestorResolver: { _ in nil },
            modelSettings: { off }, sessionResolver: { "S1" }, usageReaders: [:],
            isAgentInstalled: { _ in true }, kiloModels: { _ in [] }, modelLists: TestModelLists.none)
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                      "params": ["name": tool, "arguments": arguments]]
        let response = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: response) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        return (((result["content"] as? [[String: Any]])?.first?["text"] as? String) ?? "", result["isError"] as? Bool ?? false)
    }

    private func assertRefused(_ result: (text: String, isError: Bool), line: UInt = #line) {
        XCTAssertTrue(result.isError, result.text, line: line)
        XCTAssertTrue(result.text.contains("Settings > Providers"), result.text, line: line)
    }

    func testDelegatingToADisabledAgentIsRefused() throws {
        assertRefused(try call("linkc_delegate_task", ["to": "grok", "prompt": "do it", "files": ["a.swift"]]))
        XCTAssertTrue(try InboxStore(workspaceRoot: dir.path).load().tasks.isEmpty)
    }

    func testHandingOffToADisabledAgentIsRefused() throws {
        assertRefused(try call("linkc_handoff", ["to": "grok"]))
    }

    func testTheModelListLeavesOutADisabledAgent() throws {
        let all = try call("linkc_get_models", [:]).text
        XCTAssertFalse(all.contains("## \(AgentKind.grok.displayName)"), all)
        XCTAssertTrue(all.contains("## \(AgentKind.codex.displayName)"), all)
        assertRefused(try call("linkc_get_models", ["agent": "grok"]))
    }

    // MARK: - Usage

    func testUsageLeavesOutADisabledAgent() {
        let now = Date()
        func cap(_ agent: AgentKind) -> AgentLimitStatus {
            AgentLimitStatus(agent: agent, reason: "usage cap", limitedAt: now.addingTimeInterval(-60),
                             cooldownExpiresAt: now.addingTimeInterval(900))
        }
        let built = UsageRows.build(claude: nil, codex: nil, limits: [.grok: cap(.grok), .cursor: cap(.cursor)],
                                    isEnabled: { $0 != .grok }, now: now)
        XCTAssertEqual(built.rows.map(\.agent), [.cursor])
    }
}

/// The app side: nothing starts a disabled agent, and nothing runs its CLI.
@MainActor
final class DisabledAgentAppTests: XCTestCase {
    nonisolated(unsafe) private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-disabled-app-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private struct NullSink: NotificationSink {
        func deliver(id: String, title: String, body: String) {}
    }

    private func makeCoordinator(off: AgentKind...) -> AppCoordinator {
        var models = AgentModelSettings.seeded
        for agent in off { models.setEnabled(false, for: agent) }
        let settings = models
        let settingsDir = dir.appendingPathComponent("settings")
        return AppCoordinator(
            terminals: TerminalSessionManager(), hookServer: HookServer.forTesting(),
            notifications: NotificationManager(sink: NullSink(), now: { Date() }),
            claudePath: "/bin/cat", settingsDir: settingsDir,
            userSettingsURL: dir.appendingPathComponent("none.json"), manifestDir: settingsDir,
            agentPathResolver: { _ in "/bin/cat" }, modelSettings: { settings },
            modelLists: TestModelLists.none, deliverySettle: 0, turnEndQuietPeriod: 0, isWatching: { _ in false })
    }

    func testOpeningADisabledAgentIsRefused() {
        let coordinator = makeCoordinator(off: .agy)
        defer { coordinator.shutdown() }
        XCTAssertThrowsError(try coordinator.newSession(cwd: dir.path, agent: .agy, mode: .new)) {
            XCTAssertTrue($0.localizedDescription.contains("Settings > Providers"), $0.localizedDescription)
        }
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
    }

    /// A task queued before its agent was turned off fails with the reason, rather than waiting an hour.
    func testAQueuedTaskForADisabledAgentFailsWithTheReason() throws {
        let coordinator = makeCoordinator(off: .agy)
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: dir.path)
        let task = try inbox.createTask(from: .claude, to: .agy, tier: .standard, prompt: "do it", files: [])

        coordinator.processPendingMessages(workspacePath: dir.path)

        let after = try XCTUnwrap(try inbox.task(id: task.id))
        XCTAssertEqual(after.state, .failed)
        XCTAssertEqual(after.cancelReason?.contains("Settings > Providers"), true, after.cancelReason ?? "nil")
    }

    /// A worker already open for the agent takes no more tasks once it is turned off.
    func testAnOpenSessionOfADisabledAgentIsGivenNoTask() throws {
        let coordinator = makeCoordinator(off: .agy)
        defer { coordinator.shutdown() }
        let open = coordinator.store.create(cwd: dir.path, title: "agy", agentKind: .agy)
        coordinator.store.updateState(id: open.id, to: .ready)
        let inbox = InboxStore(workspaceRoot: dir.path)
        let task = try inbox.createTask(from: .claude, to: .agy, tier: .standard, prompt: "do it", files: [])

        coordinator.processPendingMessages(workspacePath: dir.path)

        XCTAssertEqual(try XCTUnwrap(try inbox.task(id: task.id)).state, .failed)
    }

    func testARefreshNeverRunsADisabledAgentsCLI() async {
        let ran = RanAgents()
        let refresher = ModelListRefresher(
            cache: ModelListCache(directory: dir),
            runner: { agent in await ran.add(agent); return "" },
            isEnabled: { $0 != .agy && $0 != .grok })
        await refresher.refreshNow()
        let agents = await ran.all
        XCTAssertFalse(agents.contains(.agy))
        XCTAssertTrue(agents.contains(.cursor))
    }

    /// Turned on while a refresh is past it, an agent is listed when that refresh ends.
    func testAnAgentTurnedOnDuringARefreshIsListedByIt() async {
        let ran = RanAgents()
        let switchOn = OSAllocatedUnfairLock(initialState: false)
        let refresher = ModelListRefresher(
            cache: ModelListCache(directory: dir),
            runner: { agent in
                await ran.add(agent)
                if agent == .cursor { switchOn.withLock { $0 = true } }
                return ""
            },
            isEnabled: { agent in agent != .agy || switchOn.withLock { $0 } })
        await refresher.refreshNow()
        let agents = await ran.all
        XCTAssertTrue(agents.contains(.agy))
        XCTAssertFalse(refresher.isRefreshing)
    }

    /// A brief sent as a message neither starts the agent nor is tried again every pass.
    func testAQueuedBriefForADisabledAgentFails() throws {
        let coordinator = makeCoordinator(off: .agy)
        defer { coordinator.shutdown() }
        let inbox = InboxStore(workspaceRoot: dir.path)
        var seeded = Inbox(workspacePath: dir.path)
        seeded.messages = [PendingMessage(id: "legacy", fromAgent: .claude, toAgent: .agy, prompt: "Old style brief",
                                          status: .queued, kind: .task)]
        try inbox.saveRaw(seeded)

        coordinator.dispatchMessages(workspacePath: dir.path, inboxStore: inbox)

        XCTAssertFalse(try inbox.fetchPending().contains { $0.toAgent == .agy })
        XCTAssertTrue(coordinator.store.sessions.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent(".linkc/HANDOFF.md").path))
    }

    private actor RanAgents {
        private(set) var all: [AgentKind] = []
        func add(_ agent: AgentKind) { all.append(agent) }
    }
}
