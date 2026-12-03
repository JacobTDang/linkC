import Foundation

extension MCPServer {
    /// Asks linkC to turn Remote Control on in every Claude Code session it runs, and returns its answer: one
    /// line per session. linkC answers within `RemoteControl.answerWithin` with what is known, the sessions it is
    /// still working on listed as in progress, so the wait here is a little longer than that.
    func handleRemoteControl(id: Any?) -> Data? {
        let request = OpenRequest(agent: .claude, folder: ProjectPath.canonical(workspaceRoot), prompt: nil, tier: nil, task: nil)
        do {
            try remoteControlRequests.submit(request)
        } catch {
            return toolResultResponse(id: id, text: "Error: the Remote Control request could not be written — \(error)", isError: true)
        }

        let wait = remoteControlAnswerWait
        switch remoteControlRequests.awaitAnswer(to: request.id, timeout: wait.timeout, pollInterval: wait.pollInterval,
                                                 now: wait.now, sleep: wait.sleep) {
        case .answered(let answer, let leftover):
            let note = leftover.map { " (its answer file could not be removed — \($0))" } ?? ""
            return toolResultResponse(id: id, text: answer.message + note, isError: !answer.ok)
        case .unreadable(let error, let withdrawal):
            let note = withdrawal.map { " (and the request could not be withdrawn, so linkC may still act on it — \($0))" } ?? ""
            return toolResultResponse(id: id, text: "Error: linkC's answer to the Remote Control request could not be read — \(error)\(note)", isError: true)
        case .unanswered(let withdrawal?):
            return toolResultResponse(
                id: id,
                text: "Error: linkC did not answer the Remote Control request within \(Int(wait.timeout)) seconds, and the request could not be withdrawn, so linkC may still act on it — \(withdrawal)",
                isError: true)
        case .unanswered(nil):
            return toolResultResponse(
                id: id,
                text: "Error: linkC did not pick up the Remote Control request within \(Int(wait.timeout)) seconds. The request was withdrawn, so nothing was typed into any session and trying again is safe. linkC may be not running, busy, or older than this tool (an older linkC never reads Remote Control requests; update it if this keeps happening).",
                isError: true)
        case .takenUnanswered:
            return toolResultResponse(
                id: id,
                text: "Error: linkC took the Remote Control request but did not answer within \(Int(wait.timeout)) seconds, so it may still be turning Remote Control on. Look for /rc active in the sessions' footers, or for linkC's notices, before asking again.",
                isError: true)
        }
    }
}
