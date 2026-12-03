import AppKit
import LinkCKit

extension AppModel {
    /// The panel's inspector follows the selected session while its terminal shows in the panel; with the
    /// Board, a split, an app, a screen, a shell or nothing selected, it shows every agent.
    var panelInspectorSessionId: String? {
        guard activeScreen == nil, boardProject == nil, splitProject == nil, appTab == nil,
              let id = selectedId, sessions.contains(where: { $0.id == id }) else { return nil }
        return id
    }

    /// What the inspector shows for session `sessionId`, or the overview for nil.
    func inspectorContent(for sessionId: String?, now: Date = Date()) -> InspectorContent {
        guard let sessionId, let session = sessions.first(where: { $0.id == sessionId }) else {
            return .overview(usage: usageRows(now: now), tasks: openTasks(), now: now)
        }
        let status = rowStatus(session, now: now)
        let facts = InspectorContent.SessionFacts(
            id: session.id,
            title: sessionTitles[session.id] ?? session.agentKind.shortName,
            agent: session.agentKind,
            model: session.model,
            project: URL(fileURLWithPath: session.cwd).lastPathComponent,
            folder: (session.cwd as NSString).abbreviatingWithTildeInPath,
            state: session.state,
            tone: status.tone,
            limited: status.isRateLimited,
            stateText: status.text(now: now),
            // Read only for a state that shows an action: an idle session's terminal is not asked.
            activity: ShownActivity.applies(to: session.state) ? currentActivity(session) : nil)
        let column = agentsColumn(for: session.id)
        let card = column?.cards.first { $0.id == session.id }
        return .session(facts,
                        contextFill: contextFill(session.id),
                        cache: card?.cache(at: now)?.text,
                        limits: coordinator?.knownProjects.limits[session.agentKind.rawValue] ?? [],
                        cap: agentLimit(for: session),
                        tasks: inbox(for: session.cwd)?.tasks ?? [],
                        cards: column?.cards ?? [],
                        repoProblem: column?.problem,
                        now: now)
    }

    /// Open tasks in every project that has a live session.
    func openTasks() -> [InspectorContent.ProjectTask] {
        Set(sessions.map(\.cwd)).sorted().flatMap { path in
            (inbox(for: path)?.tasks ?? []).filter(\.state.isOpen)
                .map { InspectorContent.ProjectTask(task: $0, project: URL(fileURLWithPath: path).lastPathComponent) }
        }
    }

    /// A click on an inspector row: a session goes by the agent-card rules (`AgentCardClick`); the overlay
    /// closes behind it.
    func openInspectorRow(_ id: String, beside: String?, inWindow: Bool) {
        inspectorOverlayOpen = false
        guard sessions.contains(where: { $0.id == id }) else {
            NSLog("[linkC] inspector: no live session %@ to open", id)
            surface(error: "That session has ended.")
            return
        }
        if let beside {
            openAgentCard(id, beside: beside, inWindow: inWindow)
        } else {
            focus(id)
        }
    }
}
