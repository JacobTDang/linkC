import Foundation

/// A prompt the `linkc` command asked for, waiting for its agent to be ready.
struct OpeningPrompt: Equatable {
    let text: String
    /// When the session was opened: a prompt still waiting `pasteNegotiationTimeout` later is dropped.
    let since: Date
}

extension AppCoordinator {
    /// How old a request may be and still open a session: an older one was left while linkC was not running.
    static let openRequestMaxAge: TimeInterval = 60
    /// How long an answer waits for its command before linkC removes it: the command was killed, or gave up.
    static let openAnswerMaxAge: TimeInterval = 300

    /// Answers every request the `linkc` command and `linkc_handoff` left: withdraws each before acting
    /// on it, opens its session or says why not, then clears old answers.
    func handleOpenRequests() {
        if let openRequests { answer(openRequests, with: open) }
        if let handoffRequests { answer(handoffRequests, with: handOff) }
    }

    private func answer(_ requests: OpenRequestStore, with act: (OpenRequest) -> OpenResult) {
        let pending = requests.pending()
        guard !pending.isEmpty else { return }
        for request in pending {
            // `act` refuses an agent that is off; its CLI is not run to list its models first.
            if liveModelSettings().isEnabled(request.agent),
               request.agent == .opencode || request.agent == .kilo, request.task != nil {
                let tier = request.tier ?? defaultTier(for: request.agent)
                let availability = request.agent == .kilo
                    ? kiloModelAvailability(in: request.folder, tier: tier)
                    : openCodeModelAvailability(in: request.folder, tier: tier)
                switch availability {
                case .checking:
                    continue
                case .available:
                    break
                case .refused(let reason), .uncheckable(let reason):
                    do {
                        // One its sender already gave up on is owed no answer.
                        guard try requests.withdraw(request.id) else { continue }
                        try requests.answer(request.id, with: .refused(reason))
                    } catch {
                        NSLog("[linkC] %@ request %@ could not be refused — %@",
                              request.agent.rawValue, request.id, String(describing: error))
                    }
                    continue
                }
            }
            // Withdrawn before it is acted on, so a request whose answer can't be written is never opened twice.
            // One the requester withdrew first, giving up on it, is not acted on: it was told nothing opened.
            do {
                guard try requests.withdraw(request.id) else { continue }
            } catch {
                NSLog("[linkC] open request %@ could not be withdrawn, so it is not opened — %@", request.id, String(describing: error))
                continue
            }
            let result = act(request)
            // A session waiting for its shared browser may still fail to start: answered once it has.
            guard result.ok, let sessionId = result.sessionId else {
                write(result, to: request, in: requests)
                continue
            }
            whenStarted(sessionId) { [weak self] failure in
                let started = failure.map { OpenResult.refused("\(request.agent.displayName) could not start: \($0)") } ?? result
                self?.write(started, to: request, in: requests)
            }
        }
        requests.removeStaleResults(olderThan: Self.openAnswerMaxAge, now: now())
    }

    func write(_ result: OpenResult, to request: OpenRequest, in requests: OpenRequestStore) {
        do {
            try requests.answer(request.id, with: result)
        } catch {
            NSLog("[linkC] open request %@: the answer could not be written — %@", request.id, String(describing: error))
        }
    }

    /// Why `request` is too old to act on, or nil while it is fresh.
    func staleRefusal(_ request: OpenRequest) -> OpenResult? {
        let age = now().timeIntervalSince(request.createdAt)
        guard age > Self.openRequestMaxAge else { return nil }
        return .refused("the request is \(Int(age)) seconds old (linkC was not running to see it in time); run the command again")
    }

    /// Opens the handoff `request` asks for: a session of its agent that continues its source session's
    /// work. It gets a window of its own, as a session the `linkc` command opens does.
    func handOff(_ request: OpenRequest) -> OpenResult {
        if let stale = staleRefusal(request) { return stale }
        guard let source = request.handoffFrom else { return .refused("a handoff request names no session to hand off") }
        let session: Session
        do {
            session = try handoff(from: source, to: request.agent, tier: request.tier, model: request.model,
                                  goal: request.goal, select: false)
        } catch {
            NSLog("[linkC] handoff request %@ from %@ refused — %@", request.id, source, error.localizedDescription)
            return .refused(error.localizedDescription)
        }
        onCommandSessionOpened?(session.id)
        let name = URL(fileURLWithPath: session.cwd).lastPathComponent
        return .opened(sessionId: session.id, message: "Handed off to \(request.agent.displayName) in a linkC window (\(name)).")
    }

    /// Opens `request`'s agent in its folder: a worker carrying a task pinned to it when the request
    /// carries one, else the user's own session with its prompt waiting to be typed.
    func open(_ request: OpenRequest) -> OpenResult {
        if let stale = staleRefusal(request) { return stale }
        guard request.agent != .shell else { return .refused("a shell is not an agent") }
        // Opened here, a handoff would be a plain session with no memo: it belongs in the handoff folder.
        guard request.handoffFrom == nil else {
            return .refused("a handoff goes through linkC's handoff folder; this one only opens sessions")
        }
        let folder = ProjectPath.canonical(request.folder)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory) else {
            return .refused("the folder \(request.folder) does not exist")
        }
        guard isDirectory.boolValue else { return .refused("\(request.folder) is not a folder") }
        if request.task != nil, request.prompt == nil {
            return .refused("a task needs a prompt")
        }
        // The task's text is checked before an agent is started for it: recording it below would refuse the
        // same text, but only after the session was opened, and opening a session is not free.
        if request.task != nil, let prompt = request.prompt {
            do {
                _ = try InboxStore.checkedBrief(prompt: prompt, context: request.context, outputFormat: request.outputFormat)
            } catch {
                return .refused("the task could not be recorded: \(error.localizedDescription)")
            }
        }
        let tier: ModelTier?
        if let requested = request.tier {
            guard request.agent != .freebuff else {
                return .refused("Freebuff has no tiers; it runs its own default model.")
            }
            guard request.agent != .cursor else { return .refused("cursor cannot be pinned to a model") }
            tier = requested
        } else if request.task != nil, request.agent != .cursor, request.agent != .freebuff {
            // A worker is pinned as delegation pins it. The user's own session opens as the panel opens
            // one: unpinned, so the relay never hands it a delegated task. Cursor was never tiered.
            tier = defaultTier(for: request.agent)
        } else {
            tier = nil
        }
        if let tier, resolvedModel(for: request.agent, tier: tier) == nil {
            return .refused("no model configured for \(request.agent.rawValue) tier \(tier.rawValue) — set it in linkC's Settings > Models")
        }
        let session: Session
        do {
            session = try newSession(cwd: folder, agent: request.agent, tier: tier, select: false,
                                     asWorker: request.task != nil)
        } catch {
            return .refused("\(request.agent.displayName) could not start: \(error)")
        }
        var task: TaskRecord?
        if let origin = request.task, let prompt = request.prompt {
            do {
                task = try InboxStore(workspaceRoot: folder).createTask(
                    from: origin.fromAgent, to: request.agent, fromSessionId: origin.fromSessionId,
                    targetSessionId: session.id, prompt: prompt, files: [],
                    context: request.context, outputFormat: request.outputFormat)
            } catch {
                stopSession(session.id)
                return .refused("the task could not be recorded: \(error.localizedDescription)")
            }
        } else if let prompt = request.prompt {
            openingPrompts[session.id] = OpeningPrompt(text: prompt, since: now())
        }
        let name = URL(fileURLWithPath: folder).lastPathComponent
        // A worker an agent opens for a task joins the panel, as delegated workers do; only a session the
        // user opens gets a window of its own.
        if let task {
            return .opened(
                sessionId: session.id,
                message: "Opened \(request.agent.displayName) as a worker in linkC's panel (\(name)), carrying task \(task.shortId). Follow it with linkc_get_task and close the worker with linkc_close_worker."
            )
        }
        onCommandSessionOpened?(session.id)
        return .opened(sessionId: session.id, message: "Opened \(request.agent.displayName) in a linkC window (\(name)).")
    }

    /// Whether text may be typed into `session` now: idle, paste negotiated and settled, outside the
    /// injection gap, and its agent still running in the terminal. What an opening prompt and a Remote
    /// Control run wait for; `purpose` names what is waiting, for the log.
    func isReadyForTyping(_ session: Session, terminal: TerminalSession, purpose: String) -> Bool {
        let settled = terminal.acceptsPaste
            && (terminal.pasteReadySince.map { now().timeIntervalSince($0) >= deliverySettle } ?? false)
        return isIdle(session.state) && injectionGapElapsed(sessionId: session.id) && settled
            && agentRunsInTerminal(session, purpose: purpose)
    }

    /// Types each waiting prompt into its session once the agent is ready for it: idle, paste negotiated
    /// and settled, outside the injection gap. The same readiness a task brief waits for. A prompt is also
    /// dropped, and the user told, when they type into the agent's ready composer first. A prompt whose
    /// session ended is dropped and logged; one whose agent times out or whose input does not reach its
    /// terminal is also reported to the user.
    func typeOpeningPrompts() {
        for (id, prompt) in openingPrompts {
            guard let session = store.session(id: id), session.state != .ended,
                  let terminal = terminals.session(id: id) else {
                openingPrompts[id] = nil
                NSLog("[linkC] the linkc prompt for %@ was not typed: its session ended first", id)
                continue
            }
            guard isReadyForTyping(session, terminal: terminal, purpose: "the opening prompt") else {
                if now().timeIntervalSince(prompt.since) > Self.pasteNegotiationTimeout {
                    openingPrompts[id] = nil
                    NSLog("[linkC] the linkc prompt for %@ was not typed: %@ was not ready for it within %.0fs",
                          id, session.agentKind.displayName, Self.pasteNegotiationTimeout)
                    notifications.post(
                        title: "linkC: your prompt was not typed",
                        body: "\(session.agentKind.displayName) was not ready for it within \(Int(Self.pasteNegotiationTimeout / 60)) minutes. Paste it in yourself.",
                        project: session.cwd
                    )
                }
                continue
            }
            openingPrompts[id] = nil
            if terminals.sendInput(sessionId: id, text: prompt.text) {
                recordInjection(sessionId: id, text: prompt.text, startsWork: true)
                store.updateState(id: id, to: .working)
            } else {
                NSLog("[linkC] the linkc prompt for %@ did not reach its terminal", id)
                notifications.post(
                    title: "linkC: your prompt was not typed",
                    body: "It did not reach \(session.agentKind.displayName)'s terminal. Paste it in yourself.",
                    project: session.cwd
                )
            }
        }
    }
}
