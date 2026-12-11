import os
import XCTest
@testable import LinkCKit

/// Routing and delegation judge a tier's configured model with one check: they give the same
/// reason for an unusable model and treat a model id the same way, case included. An agent's own
/// CLI is asked what it lists only for the agent a task is going to, and once.
final class MCPServerTierModelRefusalTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkc-mcp-tiermodel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempDir)
        try super.tearDownWithError()
    }

    /// Counts the times a stand-in for an agent's CLI is run.
    private final class RunCount: Sendable {
        private let runs = OSAllocatedUnfairLock(initialState: 0)
        var value: Int { runs.withLock { $0 } }
        func run() { runs.withLock { $0 += 1 } }
        func counting(_ listing: [String]) -> @Sendable (String) throws -> [String] {
            { _ in
                self.run()
                return listing
            }
        }
    }

    private let seeded = AgentModelSettings.seeded
    /// What an agent's CLI lists when every tier's model is still on offer.
    private func listing(of agent: AgentKind) -> [String] {
        ModelTier.allCases.compactMap { seeded.model(for: agent, tier: $0) }
    }

    private struct Crashed: Error, CustomStringConvertible {
        let description = "the CLI crashed"
    }

    private func server(
        settings: AgentModelSettings,
        installed: Set<AgentKind>,
        openCodeModels: @escaping @Sendable (String) throws -> [String] = { _ in [] },
        kiloModels: @escaping @Sendable (String) throws -> [String] = { _ in [] },
        lists: @escaping @Sendable () throws -> [AgentKind: AgentModelList] = TestModelLists.none
    ) -> MCPServer {
        MCPServer(
            workspaceRoot: tempDir.path,
            inboxStore: InboxStore(workspaceRoot: tempDir.path),
            environment: ["LINKC_AGENT": "claude"],
            ancestorResolver: { _ in nil },
            modelSettings: { settings },
            sessionResolver: { nil },
            usageReaders: [:],
            isAgentInstalled: { installed.contains($0) },
            openCodeModels: openCodeModels,
            kiloModels: kiloModels,
            modelLists: lists,
            knownProjects: KnownProjectsFile(url: tempDir.appendingPathComponent("projects.json")))
    }

    private func call(_ server: MCPServer, _ arguments: [String: Any]) throws -> (text: String, isError: Bool) {
        let request: [String: Any] = [
            "jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": ["name": "linkc_delegate_task", "arguments": arguments],
        ]
        let data = try XCTUnwrap(server.handleMessage(try JSONSerialization.data(withJSONObject: request)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let result = try XCTUnwrap(json["result"] as? [String: Any])
        let text = (result["content"] as? [[String: Any]])?.first?["text"] as? String ?? ""
        return (text, result["isError"] as? Bool ?? false)
    }

    /// One unusable tier model: the agent, how its standard tier is set, and what its CLI or the
    /// cached lists say.
    private struct Scenario {
        let name: String
        let agent: AgentKind
        var model: String?
        var openCodeModels: @Sendable (String) throws -> [String] = { _ in [] }
        var kiloModels: @Sendable (String) throws -> [String] = { _ in [] }
        var lists: @Sendable () throws -> [AgentKind: AgentModelList] = TestModelLists.none
    }

    private var scenarios: [Scenario] {
        [
            Scenario(name: "opencode paid", agent: .opencode, model: "opencode/paid-model"),
            Scenario(name: "kilo paid", agent: .kilo, model: "kilo/paid-model"),
            Scenario(name: "crush paid", agent: .crush, model: "openrouter/anthropic/claude-opus-4.5"),
            Scenario(
                name: "opencode gone", agent: .opencode, model: nil,
                openCodeModels: { _ in ["opencode/other-free"] }),
            Scenario(
                name: "kilo gone", agent: .kilo, model: nil,
                kiloModels: { _ in ["kilo/other:free"] }),
            Scenario(name: "agy gone", agent: .agy, model: "gemini-9-gone", lists: TestModelLists.agy),
            Scenario(
                name: "opencode listing fails", agent: .opencode, model: nil,
                openCodeModels: { _ in throw Crashed() }),
            Scenario(
                name: "kilo listing fails", agent: .kilo, model: nil,
                kiloModels: { _ in throw Crashed() }),
            Scenario(name: "lists unreadable", agent: .agy, model: nil, lists: { throw Crashed() }),
        ]
    }

    /// Whatever refuses a tier model, routing names the agent skipped for that reason and delegation
    /// opens its error with the same words.
    func testRoutingAndDelegationGiveTheSameReasonForAnUnusableTierModel() throws {
        for scenario in scenarios {
            var settings = AgentModelSettings.seeded
            if let model = scenario.model {
                settings.setModel(model, for: scenario.agent, tier: .standard)
            }
            let server = server(
                settings: settings, installed: [scenario.agent],
                openCodeModels: scenario.openCodeModels, kiloModels: scenario.kiloModels, lists: scenario.lists)

            let routed = try call(server, ["prompt": "Implement the login form and add unit tests"])
            XCTAssertTrue(routed.isError, scenario.name)
            let opening = "no installed agent is free to take this task at standard — \(scenario.agent.rawValue) skipped ("
            let closing = "). Name an agent with `to`."
            XCTAssertTrue(routed.text.hasPrefix("Error: " + opening), "\(scenario.name): \(routed.text)")
            XCTAssertTrue(routed.text.hasSuffix(closing), "\(scenario.name): \(routed.text)")
            let reason = String(routed.text.dropFirst("Error: ".count + opening.count).dropLast(closing.count))

            let delegated = try call(server, [
                "to": scenario.agent.rawValue, "prompt": "Implement the login form and add unit tests", "tier": "standard",
            ])
            XCTAssertTrue(delegated.isError, scenario.name)
            XCTAssertTrue(delegated.text.hasPrefix("Error: " + reason), "\(scenario.name): \(delegated.text)")
        }
        XCTAssertTrue(try InboxStore(workspaceRoot: tempDir.path).openTasks().isEmpty)
    }

    /// A tier model that differs from the CLI's listing only in letter case is found by routing and
    /// by delegation alike: the listing's own spelling is not the only one that counts.
    func testATierModelThatDiffersFromTheListingOnlyInCaseIsAcceptedByBothPaths() throws {
        var settings = AgentModelSettings.seeded
        settings.setModel("opencode/DeepSeek-V4.1-Flash-free", for: .opencode, tier: .light)
        settings.setModel("kilo/Nvidia/Nemotron-3.5-Lightning:free", for: .kilo, tier: .light)
        let server = server(
            settings: settings, installed: [.opencode, .kilo],
            openCodeModels: { _ in ["opencode/deepseek-v4.1-flash-free"] },
            kiloModels: { _ in ["kilo/nvidia/nemotron-3.5-lightning:free"] })

        for agent in [AgentKind.opencode, .kilo] {
            let delegated = try call(server, ["to": agent.rawValue, "prompt": "Fix the typo in README", "tier": "light"])
            XCTAssertFalse(delegated.isError, "\(agent.rawValue): \(delegated.text)")
        }
        let routed = try call(server, ["prompt": "Fix the typo in the changelog"])
        XCTAssertFalse(routed.isError, routed.text)
        let tasks = try InboxStore(workspaceRoot: tempDir.path).openTasks()
        XCTAssertEqual(tasks.count, 3)
        XCTAssertEqual(tasks.filter { $0.prompt == "Fix the typo in the changelog" }.map(\.toAgent), [.opencode])
    }

    /// A task Claude wins does not start the OpenCode or Kilo CLI, whose listing can take a minute.
    func testRoutingRunsNoFolderListingWhenClaudeWins() throws {
        let openCode = RunCount(), kilo = RunCount()
        let server = server(
            settings: seeded, installed: [.claude, .codex, .opencode, .kilo],
            openCodeModels: openCode.counting(listing(of: .opencode)), kiloModels: kilo.counting(listing(of: .kilo)))

        let result = try call(server, ["prompt": "Fix the typo in README"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(try InboxStore(workspaceRoot: tempDir.path).openTasks().map(\.toAgent), [.claude])
        XCTAssertEqual(openCode.value, 0)
        XCTAssertEqual(kilo.value, 0)
    }

    /// OpenCode picked: its CLI lists models once for routing and delegation together, and Kilo's not at all.
    func testTheAgentRoutingPicksIsListedExactlyOnce() throws {
        let openCode = RunCount(), kilo = RunCount()
        let server = server(
            settings: seeded, installed: [.opencode, .kilo, .codex],
            openCodeModels: openCode.counting(listing(of: .opencode)), kiloModels: kilo.counting(listing(of: .kilo)))

        let result = try call(server, ["prompt": "Browse the docs for this API"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(try InboxStore(workspaceRoot: tempDir.path).openTasks().map(\.toAgent), [.opencode])
        XCTAssertEqual(openCode.value, 1)
        XCTAssertEqual(kilo.value, 0)
    }

    /// The agent picked is refused by its own listing: it is skipped and the router picks again, and
    /// no agent's CLI is run twice.
    func testAnAgentItsOwnListingRefusesIsSkippedAndTheRouterPicksAgain() throws {
        let openCode = RunCount(), kilo = RunCount()
        let server = server(
            settings: seeded, installed: [.opencode, .kilo],
            openCodeModels: openCode.counting(["opencode/other-free"]), kiloModels: kilo.counting(listing(of: .kilo)))

        let result = try call(server, ["prompt": "Implement the login form and add unit tests"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(try InboxStore(workspaceRoot: tempDir.path).openTasks().map(\.toAgent), [.kilo])
        XCTAssertTrue(
            result.text.contains("opencode skipped (opencode/big-pickle (opencode tier standard) is not among the models OpenCode lists"),
            result.text)
        XCTAssertEqual(openCode.value, 1)
        XCTAssertEqual(kilo.value, 1)
    }

    /// Every agent listing its models from the app's cache is one read of the cache, not one each.
    func testRoutingReadsTheCachedModelListsOnce() throws {
        let reads = RunCount()
        let server = server(
            settings: seeded, installed: [.claude, .agy, .grok, .opencode, .kilo, .crush],
            lists: { reads.run(); return [:] })

        let result = try call(server, ["prompt": "Fix the typo in README"])

        XCTAssertFalse(result.isError, result.text)
        XCTAssertEqual(reads.value, 1)
    }

    // MARK: - OpenCode Go

    private func refusal(
        opencodeStandard model: String, lists: @escaping () throws -> [AgentKind: AgentModelList]
    ) -> TierModelRefusal? {
        var settings = AgentModelSettings.seeded
        settings.setModel(model, for: .opencode, tier: .standard)
        return TierModelRefusal.check(
            agent: .opencode, tier: .standard, settings: settings,
            sources: TierModelSources(readLists: lists, listFolder: { _ in [model] }),
            consultingFolderListing: true)
    }

    /// A tier on a Go model takes tasks while Go is connected: the subscription covers its pool.
    func testATierOnAGoModelIsUsableWhileGoIsConnected() throws {
        XCTAssertNil(refusal(opencodeStandard: "opencode-go/glm-5.3", lists: TestModelLists.goConnected))
    }

    func testATierOnAGoModelIsRefusedWhileGoIsNotConnected() throws {
        XCTAssertEqual(
            refusal(opencodeStandard: "opencode-go/glm-5.3", lists: TestModelLists.none)?.message,
            "opencode-go/glm-5.3 (opencode tier standard) is not free — OpenCode runs free models only")
    }

    /// Only the lists say whether Go is connected. When they cannot be read, the refusal says so
    /// instead of calling the Go model unfree.
    func testATierOnAGoModelSaysTheListsCannotBeReadWhenTheyCannot() throws {
        XCTAssertEqual(
            refusal(opencodeStandard: "opencode-go/glm-5.3", lists: { throw Crashed() })?.message,
            "could not read the live model lists — the CLI crashed")
    }
}
