import Foundation

extension AppCoordinator {
    /// The chat's `--resume <dsh session id>`, for a dsh session that has a session to continue; none for a new
    /// one, or for any other agent. The id is dsh's own, learned from the chat (`learnDshSessions`).
    static func dshResumeArguments(agent: AgentKind, conversationId: String?) -> [String] {
        guard agent == .dsh, let conversationId, !conversationId.isEmpty else { return [] }
        return ["--resume", conversationId]
    }

    /// For each live dsh session, reads the id its chat wrote and keeps it as the session's conversation, in
    /// the store and in the manifest, so Continue and restore reopen that dsh session. The chat writes
    /// it when the first message names the session, and again whenever it changes.
    func learnDshSessions() {
        for session in store.sessions where session.agentKind == .dsh && session.state != .ended {
            learnDshSession(session.id)
        }
    }

    func learnDshSession(_ sessionId: String) {
        guard let session = store.session(id: sessionId), session.agentKind == .dsh else { return }
        let id: String?
        do {
            id = try dshSessions.id(for: sessionId)
        } catch {
            if unreadableDshSessions.insert(sessionId).inserted {
                NSLog("[linkC] %@ (%@): could not read the id of its dsh session, so Continue cannot reopen it — %@",
                      session.title, session.cwd, String(describing: error))
            }
            return
        }
        unreadableDshSessions.remove(sessionId)
        guard let id, id != session.claudeSessionId else { return }
        store.bindConversation(id, toSession: sessionId)
        manifest.bindClaudeId(linkcId: sessionId, claudeSessionId: id)
    }

    /// Runs a deletion of dsh's session-id files and says so, in the log and to the user, when it fails.
    func reportDshCleanup(_ delete: () throws -> Void) {
        do {
            try delete()
        } catch {
            NSLog("[linkC] could not delete a dsh session's id file — %@", String(describing: error))
            notifications.postLocal(title: "linkC: could not delete a dsh session's file", body: String(describing: error))
        }
    }
}
