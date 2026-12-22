import Foundation

/// The user's own text for a session, sent from the prompt bar: typed into its terminal as they would type it,
/// unframed and without waiting for the agent to be idle. Nothing goes through the inbox, whose messages are one
/// agent's words to another.
extension AppCoordinator {
    /// The session the prompt bar sends to in `project`: of its live sessions in `labelled`, the selected one,
    /// else the one opened last. `projectOf` names the project a session is listed under.
    func promptBarTarget(
        in project: String, labelled: Set<String>, projectOf: (Session) -> String
    ) -> PromptBarTarget? {
        let project = ProjectPath.canonical(project)
        let bound = store.sessions.filter {
            labelled.contains($0.id) && $0.state != .ended && $0.agentKind != .shell && projectOf($0) == project
        }
        guard let session = bound.first(where: { $0.id == terminals.selectedId }) ?? bound.last else { return nil }
        // The paste settle counts from the first look at the terminal: looked at now, it is over by the time
        // the user has typed their text.
        _ = terminals.session(id: session.id)?.acceptsPaste
        return PromptBarTarget(
            sessionId: session.id, title: sessionTitles?()[session.id] ?? session.title, agent: session.agentKind)
    }

    /// Types `text` into the session and submits it, or says why it waits or cannot. A working session is typed
    /// into at once: every agent linkC runs keeps what is typed during a turn and takes it when it can. What the
    /// session shows is looked at first, since the text's Return answers a question or sends a draft that is there.
    /// DeepSeek's chat shows no draft during a run, so one the user may have begun there is waited out.
    func sendDirectly(_ text: String, to sessionId: String) -> DirectSend {
        guard let session = store.session(id: sessionId), session.state != .ended else {
            return .refused("that session has ended")
        }
        let agent = session.agentKind.shortName
        guard let terminal = terminals.session(id: sessionId), terminal.isRunning else {
            return .refused("\(agent) has exited")
        }
        guard !remoteControl.holds(sessionId) else {
            return .refused("Remote Control is being turned on in \(agent)")
        }
        guard session.state != .starting else { return .waiting("\(agent) is still starting") }
        guard openingPrompts[sessionId] == nil else {
            return .waiting("\(agent) has not been given its first prompt yet")
        }
        if session.agentKind == .dsh, session.state == .working,
           let lastKey = remoteControl.lastUserInput[sessionId], lastKey > session.turnStartedAt {
            return .waiting("\(agent) holds keys you pressed there until its run ends")
        }
        guard agentRunsInTerminal(session, purpose: "the prompt bar's text") else {
            return .refused("\(agent) is not running in that terminal")
        }
        guard injectionGapElapsed(sessionId: sessionId) else {
            return .waiting("linkC typed into \(agent) a moment ago")
        }
        let settled = pasteSettled(sessionId: sessionId)
        guard settled || pasteWaitIsOver(for: session) else { return .waiting("\(agent) is not ready for input yet") }
        if let refusal = refusal(of: session, terminal: terminal) { return .refused(refusal) }

        let lines = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        guard terminals.sendInput(sessionId: sessionId, text: settled ? lines : Self.oneLine(lines)) else {
            return .refused("the text did not reach \(agent)'s terminal")
        }
        recordInjection(sessionId: sessionId, text: lines, startsWork: true)
        adoptWorker(sessionId)
        return .sent
    }

    /// Why what `session` shows cannot take a text now; nil when it can, or when its screen does not say.
    private func refusal(of session: Session, terminal: TerminalSession) -> String? {
        let agent = session.agentKind.shortName
        let asking = "\(agent) is asking something: answer it there first"
        switch ComposerScreen.read(terminal.screenSnapshot().rows, plainRows: terminal.plainRows, agent: session.agentKind) {
        case .empty: return nil
        case .draft: return "\(agent)'s prompt already holds a draft: send or clear it there first"
        case .menu: return asking
        case .noPrompt: return "\(agent) shows no prompt to type into"
        case .unreadable: return session.state == .waitingPermission ? asking : nil
        }
    }
}
