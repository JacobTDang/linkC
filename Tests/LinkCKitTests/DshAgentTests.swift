import XCTest
@testable import LinkCKit

/// DeepSeek Harness as a linkC agent (docs/superpowers/specs/2026-12-07-dsh-agent-design.md): its
/// identity, its launch (the bundled `linkc-cli dsh`, which needs `dsh` on PATH), its OpenRouter
/// free-only models, and every table a new agent kind joins.
final class DshAgentTests: XCTestCase {
    private let home = FileManager.default.homeDirectoryForCurrentUser.path

    // MARK: - Identity

    func testDshIsShownAsDeepSeek() {
        XCTAssertEqual(AgentKind.dsh.rawValue, "dsh")
        XCTAssertEqual(AgentKind.dsh.pillText, "DEEPSEEK")
        XCTAssertEqual(AgentKind.dsh.displayName, "DeepSeek")
        XCTAssertEqual(AgentKind.dsh.shortName, "DeepSeek")
        XCTAssertEqual(AgentKind.dsh.brandColorHex, "#4D6BFE")
    }

    func testDshIsAPeerAndNamesItsModelOnEveryLaunch() {
        XCTAssertTrue(AgentKind.peers.contains(.dsh))
        XCTAssertTrue(AgentKind.alwaysNamesModel.contains(.dsh))
        XCTAssertFalse(AgentKind.dsh.isLongTaskOnly)
    }

    func testDshHasALogoDrawnInItsOwnColour() throws {
        let logo = try XCTUnwrap(AgentKind.dsh.logo)
        XCTAssertFalse(logo.isTemplate)
        XCTAssertTrue(logo.svg.contains("#4D6BFE"))
    }

    // MARK: - Launch

    /// The terminal runs linkC's own REPL, `linkc-cli dsh`; the descriptor's binary is that CLI.
    func testTheDescriptorRunsTheBundledCLIsDshCommand() {
        let dsh = AgentDescriptor.descriptor(for: .dsh)
        XCTAssertEqual(dsh.kind, .dsh)
        XCTAssertEqual(dsh.binaryName, "linkc-cli")
        XCTAssertEqual(Array(dsh.defaultCandidatePaths.suffix(2)),
                       ["\(home)/.local/bin/linkc", "/Applications/linkC.app/Contents/MacOS/linkc-cli"])
        XCTAssertEqual(dsh.continueArgs, [])
        XCTAssertEqual(dsh.resumeArgs, [])
        for mode in [LaunchMode.new, .continueLast, .resume] {
            XCTAssertEqual(AgentDescriptor.arguments(for: .dsh, mode: mode, sessionId: "S-1"), ["dsh"], "\(mode)")
        }
    }

    func testTheModelGoesToTheREPLAsAFlagAndEffortIsNotSupported() {
        XCTAssertEqual(AgentModelCatalog.launchArguments(model: "nvidia/nemotron-3.5-super-vl:free", for: .dsh),
                       ["--model", "nvidia/nemotron-3.5-super-vl:free"])
        XCTAssertEqual(AgentModelCatalog.effortLaunchArguments(effort: .high, for: .dsh), [])
        XCTAssertFalse(AgentEffortSupport.forAgent(.dsh).isSupported)
    }

    func testADshTerminalAddsNothingToItsEnvironmentAndTakesNoBrowser() {
        XCTAssertEqual(AgentDescriptor.environment(for: .dsh, home: URL(fileURLWithPath: "/Users/someone")), [:])
        XCTAssertNil(AgentDescriptor.browserDelivery(for: .dsh))
    }

    // MARK: - Installed means dsh resolves

    func testSearchDirectoriesAreThoseOnPathThenTheUsualNodeBinFolders() {
        let dirs = DshInstall.searchDirectories(path: "/usr/bin:relative/bin:/opt/homebrew/bin", home: "/Users/someone")
        XCTAssertEqual(dirs.first, "/usr/bin")
        XCTAssertFalse(dirs.contains("relative/bin"), "a relative PATH entry names whatever folder the process runs in")
        XCTAssertEqual(dirs.filter { $0 == "/opt/homebrew/bin" }.count, 1)
        for extra in ["/Users/someone/.local/bin", "/usr/local/bin", "/Users/someone/.npm-global/bin"] {
            XCTAssertTrue(dirs.contains(extra), extra)
        }
    }

    func testResolveFindsTheFirstExecutableDsh() {
        let found = DshInstall.resolve(in: ["/a", "/b", "/c"], isExecutable: { $0 == "/b/dsh" || $0 == "/c/dsh" })
        XCTAssertEqual(found, "/b/dsh")
        XCTAssertNil(DshInstall.resolve(in: ["/a"], isExecutable: { _ in false }))
    }

    // MARK: - Free-only models

    func testOnlyOpenRouterFreeIdsAreFree() {
        XCTAssertTrue(DshFreeModels.isFree("nvidia/nemotron-3.5-super-vl:free"))
        XCTAssertTrue(DshFreeModels.isFree("  nvidia/nemotron-3.5-lightning:free \n"))
        XCTAssertFalse(DshFreeModels.isFree("nvidia/nemotron-3.5-super-vl"), "no :free suffix")
        XCTAssertFalse(DshFreeModels.isFree("openrouter/nvidia/nemotron-3.5-super-vl:free"), "dsh's ids carry no provider prefix")
        XCTAssertFalse(DshFreeModels.isFree(":free"))
        XCTAssertFalse(DshFreeModels.isFree("/x:free"))
        XCTAssertFalse(DshFreeModels.isFree("x/:free"))
        XCTAssertFalse(DshFreeModels.isFree("nemotron:free"), "an OpenRouter id is <vendor>/<model>")
        XCTAssertFalse(DshFreeModels.isFree("a/b c:free"))
        XCTAssertFalse(DshFreeModels.isFree("a/b\":free"), "a quote would break out of the overlay's YAML string")
        XCTAssertFalse(DshFreeModels.isFree(""))
    }

    func testTheSeededTiersAreNemotronOnLightAndStandardAndDeepIsUnconfigured() {
        let seeded = AgentModelSettings.seeded
        XCTAssertEqual(seeded.model(for: .dsh, tier: .light), "nvidia/nemotron-3.5-super-vl:free")
        XCTAssertEqual(seeded.model(for: .dsh, tier: .standard), "nvidia/nemotron-3.5-super-vl:free")
        XCTAssertNil(seeded.model(for: .dsh, tier: .deep), "deep is empty: delegation refuses it loudly")
        XCTAssertEqual(seeded.defaultTier(for: .dsh), .standard)
        XCTAssertNil(seeded.effort(for: .dsh, tier: .standard))
    }

    func testTheModelListIsTheSeededNemotronAndTheTiersAdd() {
        XCTAssertEqual(ModelListParser.fixed(for: .dsh)?.map(\.id), ["nvidia/nemotron-3.5-super-vl:free"])
        XCTAssertFalse(ModelListParser.listedAgents.contains(.dsh), "dsh has no CLI listing")
        XCTAssertThrowsError(try ModelListParser.listing("x", for: .dsh))
        var settings = AgentModelSettings.seeded
        settings.setModel("nvidia/nemotron-3-ultra-550b-a55b:free", for: .dsh, tier: .deep)
        XCTAssertEqual(ModelListCache.available(for: .dsh, lists: [:], settings: settings).map(\.id),
                       ["nvidia/nemotron-3.5-super-vl:free", "nvidia/nemotron-3-ultra-550b-a55b:free"])
    }

    func testSettingsRefusesAPaidDshModel() {
        XCTAssertNil(TierModelChoices.validationError(forTypedId: "nvidia/nemotron-3.5-super-vl:free", agent: .dsh))
        XCTAssertEqual(TierModelChoices.validationError(forTypedId: "deepseek/deepseek-v4", agent: .dsh),
                       "deepseek/deepseek-v4 is not a free DeepSeek model")
        let choices = TierModelChoices.make(
            agent: .dsh, lists: [:], settings: .seeded, current: "nvidia/nemotron-3.5-super-vl:free")
        XCTAssertEqual(choices.optionLabels, ["nvidia/nemotron-3.5-super-vl:free", TierModelChoices.otherLabel])
    }

    func testTheTierRefusalCheckAppliesTheFreeRule() {
        var settings = AgentModelSettings.seeded
        settings.setModel("deepseek/deepseek-v4", for: .dsh, tier: .light)
        let refusal = TierModelRefusal.check(
            agent: .dsh, tier: .light, settings: settings,
            sources: TierModelSources(readLists: { [:] }, listFolder: { _ in [] }),
            consultingFolderListing: false)
        XCTAssertEqual(refusal?.message,
                       "deepseek/deepseek-v4 (dsh tier light) is not free — DeepSeek runs free models only")
    }

    // MARK: - The tables a new agent joins

    /// "deepseek" stays the Board's model-vendor tech; only "dsh" names the agent.
    func testAComponentNamedDshIsTheDshAgent() {
        XCTAssertEqual(BoardTech.agent(for: BoardComponent(name: "dsh", kind: .service)), .dsh)
        XCTAssertEqual(BoardTech.agent(for: BoardComponent(name: "x", kind: .service, tech: "dsh")), .dsh)
        XCTAssertNil(BoardTech.agent(for: BoardComponent(name: "DeepSeek", kind: .service)))
    }

    func testDshIsDetectedByItsLinkAndNotByTheLinkCCLI() {
        XCTAssertEqual(ProcessSnooper.detectAgent(inPath: "/opt/homebrew/bin/dsh"), .dsh)
        XCTAssertEqual(ProcessSnooper.detectAgent(inPath: "/Users/someone/.npm-global/bin/dsh"), .dsh)
        XCTAssertNil(ProcessSnooper.detectAgent(inPath: "/Users/someone/.local/bin/linkc"),
                     "the REPL's own process is linkC's CLI, which other agents also run")
    }

    /// The chat a dsh terminal runs is `linkc-cli dsh` (or its `linkc` link); that process lives as long as
    /// the session, while the `dsh` of one run is a node process that lives only for that run.
    func testTheREPLProcessIsDshByItsArguments() {
        let bundled = "/Applications/linkC.app/Contents/MacOS/linkc-cli"
        XCTAssertEqual(ProcessSnooper.detectAgent(inPath: bundled, arguments: ["linkc-cli", "dsh"]), .dsh)
        XCTAssertEqual(ProcessSnooper.detectAgent(inPath: "/Users/someone/.local/bin/linkc", arguments: ["linkc", "dsh", "--model", "a/b:free"]), .dsh)
        XCTAssertNil(ProcessSnooper.detectAgent(inPath: bundled, arguments: ["linkc-cli", "claude"]))
        XCTAssertNil(ProcessSnooper.detectAgent(inPath: bundled, arguments: ["linkc-cli"]))
        XCTAssertNil(ProcessSnooper.detectAgent(inPath: "/usr/bin/vim", arguments: ["vim", "dsh"]))
        XCTAssertEqual(ProcessSnooper.detectAgent(inPath: "/opt/homebrew/bin/dsh", arguments: ["dsh"]), .dsh)
        XCTAssertEqual(ProcessSnooper.detectAgent(inPath: "/opt/homebrew/bin/claude", arguments: ["claude", "dsh"]), .claude,
                       "the path names the agent first")
    }

    private func entry(_ id: String, conversation: String? = nil, worker: Bool = false) -> RestorableSession {
        RestorableSession(
            linkcId: id, claudeSessionId: conversation, cwd: "/p/linkC", title: "t", agentKind: .dsh,
            wasActiveOnQuit: true, endedAt: nil, isWorker: worker)
    }

    /// A dsh entry reopens the dsh session it recorded, and one with none opens a new session: neither
    /// contests another entry, only two entries on one dsh session do.
    func testDshEntriesComeBackOnTheirOwnSessions() {
        XCTAssertEqual(RelaunchPlan.conversationToReopen(entry("A", conversation: "session-1"), as: .dsh), "session-1")
        XCTAssertEqual(RelaunchPlan.make(entries: [entry("A"), entry("B")], workersHoldingTasks: []),
                       RelaunchPlan(relaunch: ["A", "B"], toEarlier: [], drop: []))
        XCTAssertEqual(
            RelaunchPlan.make(entries: [entry("A", conversation: "session-1"), entry("B", conversation: "session-2")],
                              workersHoldingTasks: []),
            RelaunchPlan(relaunch: ["A", "B"], toEarlier: [], drop: []))
        XCTAssertEqual(
            RelaunchPlan.make(entries: [entry("A", conversation: "session-1"), entry("B", conversation: "session-1")],
                              workersHoldingTasks: []),
            RelaunchPlan(relaunch: ["B"], toEarlier: ["A"], drop: []))
    }

    /// dsh's free OpenRouter models publish no quota locally, so its row shows only a cap linkC saw.
    func testTheUsageSectionShowsADshCapBetweenCrushAndAgy() {
        XCTAssertEqual(UsageRows.order, [.claude, .codex, .cursor, .grok, .opencode, .freebuff, .kilo, .crush, .dsh, .agy])
        let now = Date()
        let cap = AgentLimitStatus(
            agent: .dsh, reason: "usage cap", limitedAt: now.addingTimeInterval(-60),
            cooldownExpiresAt: now.addingTimeInterval(1200))
        let rows = UsageRows.build(claude: nil, codex: nil, limits: [.dsh: cap], now: now)
        XCTAssertEqual(rows.map(\.agent), [.dsh])
    }
}
