import XCTest
@testable import LinkCKit

/// What the coordinator tells mods: its sessions' changes, and the usage limits it records and lets go.
///
/// Banner phrases are joined from words here so that reading or printing this file never puts a live
/// limit banner on a terminal linkC is watching.
@MainActor
final class AppCoordinatorModEventsTests: XCTestCase {
    nonisolated(unsafe) private var workspace: URL!

    override func setUpWithError() throws {
        workspace = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-events-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: workspace)
    }

    private var rateLimitBanner: String { ["Rate", "limit", "exceeded"].joined(separator: " ") }

    private func collect(from coordinator: AppCoordinator) -> EventLog {
        let log = EventLog()
        coordinator.onModEvent = { log.events.append($0) }
        return log
    }

    private final class EventLog {
        var events: [ModEvent] = []
        var names: [ModEventName] { events.map(\.name) }
    }

    func testSessionChangesReachTheModEventSink() {
        let coordinator = AppCoordinator(workspaceDir: workspace)
        defer { coordinator.shutdown() }
        let log = collect(from: coordinator)

        coordinator.store.create(cwd: workspace.path, title: "Fix it", id: "S1", agentKind: .codex)
        coordinator.store.updateState(id: "S1", to: .ready)      // starting -> ready: the same bucket, quiet
        coordinator.store.updateState(id: "S1", to: .working)
        coordinator.store.updateState(id: "S1", to: .finished)
        coordinator.store.remove(id: "S1")

        XCTAssertEqual(log.names, [.sessionStarted, .sessionWorking, .sessionWaiting, .sessionEnded])
        XCTAssertTrue(log.events.allSatisfy { $0.project == ProjectPath.canonical(workspace.path) })
        guard case .object(let started) = log.events[0].payload else { return XCTFail("no payload") }
        XCTAssertEqual(started["agent"], .string("codex"))
        XCTAssertEqual(started["title"], .string("Fix it"))
    }

    func testAHookEventThatMovesASessionIsHeardOnce() {
        let coordinator = AppCoordinator(workspaceDir: workspace)
        defer { coordinator.shutdown() }
        coordinator.store.create(cwd: workspace.path, title: "t", id: "S1")
        let log = collect(from: coordinator)

        coordinator.handle(HookEvent(kind: .userPromptSubmit, linkcSessionId: "S1", claudeSessionId: nil, cwd: nil))
        coordinator.handle(HookEvent(kind: .userPromptSubmit, linkcSessionId: "S1", claudeSessionId: nil, cwd: nil))
        coordinator.handle(HookEvent(kind: .sessionEnd, linkcSessionId: "S1", claudeSessionId: nil, cwd: nil))

        XCTAssertEqual(log.names, [.sessionWorking, .sessionEnded], "ending is heard once, though the state and the removal both say so")
    }

    func testARecordedLimitIsHeardOnceAndClearsWhenItsTimeComes() throws {
        let coordinator = AppCoordinator(workspaceDir: workspace)
        defer { coordinator.shutdown() }
        let id = "S1"
        coordinator.store.create(cwd: workspace.path, title: id, id: id, agentKind: .codex)
        coordinator.store.updateState(id: id, to: .ready)
        let term = coordinator.terminals.makeSession(id: id, cwd: workspace.path, title: id, agentKind: .codex)
        term.terminalView.getTerminal().resize(cols: 120, rows: ScreenFixture.height)
        term.terminalView.feed(text: ScreenFixture.terminalInput(spinnerSeconds: nil))
        let log = collect(from: coordinator)

        term.terminalView.feed(text: "\r\n\(rateLimitBanner)")
        coordinator.sampleAgentStates()
        coordinator.sampleAgentStates()

        let hits = log.events.filter { $0.name == .limitHit }
        XCTAssertEqual(hits.count, 1)
        let live = try XCTUnwrap(try InboxStore(workspaceRoot: workspace.path).isAgentLimited(agent: .codex))
        XCTAssertEqual(hits.first?.project, ProjectPath.canonical(workspace.path))
        XCTAssertEqual(hits.first?.payload, ModEvents.limit(
            .limitHit, agent: .codex, pool: nil, project: ProjectPath.canonical(workspace.path), resetsAt: live.cooldownExpiresAt).payload,
            "the event says when the limit that was really recorded ends")

        coordinator.emitClearedModLimits(at: live.cooldownExpiresAt.addingTimeInterval(-1))
        XCTAssertEqual(log.events.filter { $0.name == .limitCleared }.count, 0)
        coordinator.emitClearedModLimits(at: live.cooldownExpiresAt)
        coordinator.emitClearedModLimits(at: live.cooldownExpiresAt.addingTimeInterval(60))
        XCTAssertEqual(log.events.filter { $0.name == .limitCleared }.count, 1)
    }
}
