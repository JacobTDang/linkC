import Foundation

/// The Remote Control runs in progress and the requests waiting on them.
struct RemoteControlWork {
    /// A request waiting for its answer, and when it is answered with what is known whether or not its sessions are done.
    struct Answer {
        let request: OpenRequest
        let sessionIds: [String]
        let by: Date
    }

    /// One run per session, by session id. A session is typed into once, whoever asks.
    var runs: [String: RemoteControlRun] = [:]
    var answers: [Answer] = []
    /// When the user last pressed a key in each session, by session id.
    var lastUserInput: [String: Date] = [:]

    var isEmpty: Bool { runs.isEmpty && answers.isEmpty }

    /// Whether a run has typed its command into the session and is still reading the screen for the result. The
    /// relay delivers nothing into such a session: a brief pasted over the dialog would answer it.
    func holds(_ sessionId: String) -> Bool { runs[sessionId]?.isWatching ?? false }
}

extension AppCoordinator {
    /// Takes the requests `linkc_remote_control` left, starts a run in every Claude Code session that has none,
    /// takes each run a step further, and answers the requests whose runs are done or whose time is up. A run
    /// outlives its request's answer: the session is typed into once it is idle, however long that takes, and a
    /// failure after the answer reaches the user as a notice.
    func handleRemoteControl() {
        guard let requests = remoteControlRequests else { return }
        takeRemoteControlRequests(from: requests)
        advanceRemoteControlRuns()
        answerRemoteControlRequests(in: requests)
    }

    private func takeRemoteControlRequests(from requests: OpenRequestStore) {
        let pending = requests.pending()
        guard !pending.isEmpty else { return }
        for request in pending {
            // Withdrawn before it is acted on, so a request whose answer can't be written is never acted on twice.
            // One the sender withdrew first, giving up on it, is not acted on: it was told nothing was typed.
            do {
                guard try requests.withdraw(request.id) else { continue }
            } catch {
                NSLog("[linkC] Remote Control request %@ could not be withdrawn, so it is not acted on — %@", request.id, String(describing: error))
                continue
            }
            if let stale = staleRefusal(request) {
                write(stale, to: request, in: requests)
                continue
            }
            let targets = RemoteControl.targets(among: store.sessions)
            let titles = sessionTitles?() ?? [:]
            let reported = Set(remoteControl.answers.flatMap(\.sessionIds))
            for session in targets {
                // A session already being turned on is not typed into again: this request waits for the same run.
                // A run an unanswered request still reports is kept too, done or not: a new run would change what it says.
                if let running = remoteControl.runs[session.id], running.outcome == nil || reported.contains(session.id) { continue }
                let baseline = terminals.session(id: session.id).map { RemoteControlScreen.read($0.screenSnapshot().rows) } ?? .nothing
                remoteControl.runs[session.id] = RemoteControlRun(
                    name: RemoteControl.name(cwd: session.cwd, title: titles[session.id]), startedAt: now(), baseline: baseline)
            }
            remoteControl.answers.append(.init(
                request: request, sessionIds: targets.map(\.id), by: now().addingTimeInterval(RemoteControl.answerWithin)))
        }
        requests.removeStaleResults(olderThan: Self.openAnswerMaxAge, now: now())
    }

    private func advanceRemoteControlRuns() {
        for (id, var run) in remoteControl.runs where run.outcome == nil {
            advance(&run, sessionId: id)
            remoteControl.runs[id] = run
        }
    }

    /// One look at a session: reads its screen, does what the run says, and tells the user if the run failed. A
    /// session that is gone ends its run with no notice: whoever closed it knows.
    private func advance(_ run: inout RemoteControlRun, sessionId id: String) {
        guard let session = store.session(id: id), session.state != .ended, let terminal = terminals.session(id: id) else {
            run.fail(RemoteControl.sessionClosed)
            return
        }
        // The run was for a Claude Code session: what runs in an adopted terminal now is another agent, and its
        // screen is not Claude's.
        guard session.agentKind == .claude else {
            run.fail(RemoteControl.agentChanged)
            reportFailure(of: run, in: session)
            return
        }
        let rows = terminal.screenSnapshot().rows
        let reading = RemoteControlScreen.read(rows)
        // An idle session is still not typed into within `userQuiet` of the user's last key, or while their draft
        // or another menu is on its screen, or with no prompt on it at all. A draft is text in the composer that is
        // not drawn dim: the dimmed example an empty box shows is the agent's own.
        let idle = isReadyForTyping(session, terminal: terminal, purpose: "Remote Control's command")
        let blocker = idle ? RemoteControlRun.Blocker(input: RemoteControlScreen.input(in: rows, plainRows: terminal.plainRows)) : nil
        let quiet = remoteControl.lastUserInput[id].map { now().timeIntervalSince($0) >= RemoteControl.userQuiet } ?? true
        let ready = idle && quiet
        switch run.advance(reading: reading, isReadyToType: ready, blockedBy: blocker, now: now()) {
        case .none:
            break
        case .type(let command):
            if terminals.sendInput(sessionId: id, text: command) {
                recordInjection(sessionId: id, text: command)
            } else {
                run.fail("the command did not reach its terminal")
            }
        case .press(let keys):
            // An arrow and Enter at a shell would run its last command.
            if !agentRunsInTerminal(session, purpose: "Remote Control's keys") {
                run.fail("the agent in that terminal ended")
            } else if !terminal.sendKeys(keys.map(\.sequence)) {
                NSLog("[linkC] the keys for Remote Control's dialog did not reach %@'s terminal", id)
                run.fail("the keys did not reach its terminal")
            }
        }
        reportFailure(of: run, in: session)
    }

    /// Tells the user, in the log and a notice, that `run` failed; nothing for one that did not.
    func reportFailure(of run: RemoteControlRun, in session: Session) {
        guard case .failed(let reason) = run.outcome else { return }
        NSLog("[linkC] Remote Control did not turn on in %@ — %@", run.name, reason)
        notifications.post(title: "linkC: Remote Control did not turn on", body: "\(run.name): \(reason)", project: session.cwd)
    }

    private func answerRemoteControlRequests(in requests: OpenRequestStore) {
        var waiting: [RemoteControlWork.Answer] = []
        for answer in remoteControl.answers {
            let results = answer.sessionIds.map { id in
                (name: remoteControl.runs[id]?.name ?? id, outcome: remoteControl.runs[id]?.outcome ?? .inProgress)
            }
            guard now() >= answer.by || !results.contains(where: { $0.outcome == .inProgress }) else {
                waiting.append(answer)
                continue
            }
            write(OpenResult(ok: !results.contains { $0.outcome.isFailure }, sessionId: nil, message: RemoteControl.report(results)),
                  to: answer.request, in: requests)
        }
        remoteControl.answers = waiting
        let reported = Set(waiting.flatMap(\.sessionIds))
        remoteControl.runs = remoteControl.runs.filter { $0.value.outcome == nil || reported.contains($0.key) }
    }
}
