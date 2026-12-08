import XCTest
@testable import LinkCKit

/// The agent bridge end to end: a repo mod runs in `ModHost`, an agent calls `linkc_mod_post` through the real
/// tool, and the mod's tab redraws with what was posted.
@MainActor
final class ModAgentBridgeTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 0])

    /// `linkc-mcp` as an agent in the project would run it, writing where the host watches.
    private func agent(in project: String? = nil) -> MCPServer {
        MCPServer(
            workspaceRoot: project ?? harness.projectA, environment: ["LINKC_AGENT": "claude", "LINKC_SESSION": "agent-session"],
            ancestorResolver: { _ in nil }, modelSettings: { .seeded }, sessionResolver: { nil }, usageReaders: [:],
            modelLists: TestModelLists.none, modPosts: harness.postWriter)
    }

    private func installProgress() throws -> URL {
        try harness.writeMod(
            "progress", in: harness.repoMods(harness.projectA), manifest: ModFixtures.postedProgress.manifest,
            index: ModFixtures.postedProgress.index)
    }

    private var progress: ModID { ModID(scope: .repo(project: harness.projectA), name: "progress") }

    private func tab(_ host: ModHost) -> [ModElement]? {
        host.surfaces(.tab, project: harness.projectA).first { $0.mod == progress }?.elements
    }

    func testAPostFromTheToolRedrawsTheTab() async throws {
        let sheet = URL(fileURLWithPath: harness.projectA).appendingPathComponent("progress/sheet-01.png")
        try FileManager.default.createDirectory(at: sheet.deletingLastPathComponent(), withIntermediateDirectories: true)
        try png.write(to: sheet)
        _ = try installProgress()
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        XCTAssertEqual(host.mods.first?.state, .on)
        XCTAssertEqual(tab(host), [.text("waiting for the agent", tone: .tertiary, bold: false)])

        let result = try mcpCall(agent(), "linkc_mod_post", [
            "mod": "progress", "data": ["step": "retest boo-louder", "pct": 0.4], "image": "progress/sheet-01.png",
        ])
        XCTAssertFalse(result.isError, result.text)
        harness.firePosts(progress)
        await harness.settle { self.tab(host)?.count == 3 }

        let elements = try XCTUnwrap(tab(host))
        XCTAssertEqual(elements[0], .text("retest boo-louder", tone: .primary, bold: true))
        XCTAssertEqual(elements[1], .meter(label: "run", value: 0.4, detail: "40%"))
        guard case .image(_, let maxHeight, let source) = elements[2] else { return XCTFail("no image: \(elements[2])") }
        XCTAssertEqual(maxHeight, 12)
        XCTAssertEqual(source, .bytes(png))

        _ = try mcpCall(agent(), "linkc_mod_post", ["mod": "progress", "data": ["step": "retest done", "pct": 1]])
        harness.firePosts(progress)
        await harness.settle { self.tab(host)?.first == .text("retest done", tone: .primary, bold: true) }
        XCTAssertEqual(tab(host)?.count, 2, "no picture in the newest post")
        XCTAssertEqual(tab(host)?[1], .meter(label: "run", value: 1, detail: "100%"))
    }

    func testAReloadedModDrawsTheNewestPostAtOnce() async throws {
        let folder = try installProgress()
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        _ = try mcpCall(agent(), "linkc_mod_post", ["mod": "progress", "data": ["step": "halfway", "pct": 0.5]])

        // The owner edits the mod and trusts it again; the new run draws the newest post without waiting for another.
        try Data((ModFixtures.postedProgress.index + "\n// edited\n").utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.watchers.fire()
        await harness.settleReload(host)
        XCTAssertEqual(harness.asked.count, 2, "changed code is asked about again")
        XCTAssertEqual(tab(host)?.first, .text("halfway", tone: .primary, bold: true))
    }

    func testTheToolFollowsWhatTheOwnerDecidesAboutTheMod() async throws {
        let folder = try installProgress()
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA])
        let call = { try mcpCall(self.agent(), "linkc_mod_post", ["mod": "progress", "data": ["step": "x", "pct": 0.5]]) }
        XCTAssertFalse(try call().isError)

        await host.setEnabled(progress, false)
        XCTAssertTrue(try call().text.contains("is off"), "turned off in Settings")

        await host.setEnabled(progress, true)
        XCTAssertFalse(try call().isError)

        // The code changes and the owner says no: the agent is told the mod is not trusted.
        try Data((ModFixtures.postedProgress.index + "\n// pulled\n").utf8).write(to: folder.appendingPathComponent("index.ts"))
        harness.trustAnswer = false
        harness.watchers.fire()
        await harness.settleReload(host)
        let refused = try call()
        XCTAssertTrue(refused.isError)
        XCTAssertTrue(refused.text.contains("is not trusted yet"), refused.text)
    }

    func testAnAgentInAnotherProjectReachesNeitherTheRepoModNorItsPosts() async throws {
        _ = try installProgress()
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA, harness.projectB])
        let result = try mcpCall(agent(in: harness.projectB), "linkc_mod_post", ["mod": "progress", "data": ["step": "x", "pct": 0.5]])
        XCTAssertTrue(result.isError)
        XCTAssertTrue(result.text.hasPrefix(#"Error: no mod named "progress""#), result.text)
        XCTAssertEqual(try ModPosts.names(in: harness.postFolder(progress)).count, 0)
    }

    func testAUserModTakesPostsFromAgentsInAnyProject() async throws {
        try harness.writeMod("progress", manifest: ModFixtures.postedProgress.manifest, index: ModFixtures.postedProgress.index)
        let host = try harness.makeHost()
        await host.start(projects: [harness.projectA, harness.projectB])
        let user = ModID(scope: .user, name: "progress")
        XCTAssertFalse(try mcpCall(agent(in: harness.projectB), "linkc_mod_post", ["mod": "progress", "data": ["step": "from B", "pct": 0.1]]).isError)
        harness.firePosts(user)
        await harness.settle { host.surfaces(.tab, project: nil).first?.elements.first == .text("from B", tone: .primary, bold: true) }
    }
}
