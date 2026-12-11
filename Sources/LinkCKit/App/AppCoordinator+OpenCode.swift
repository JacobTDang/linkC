import Foundation

/// What linkC does differently for OpenCode. See docs/superpowers/specs/2026-11-07-opencode-agent-design.md.
extension AppCoordinator {
    /// What an OpenCode terminal adds to `LINKC_SESSION`: no update dialog, and an inline config
    /// with the session's model — OpenCode's TUI takes no model flag — and linkC's tool server, so
    /// the tools are there even when registering in `opencode.json` failed. The server entry carries
    /// no session id: OpenCode hands its own environment, `LINKC_SESSION` included, to the servers
    /// it starts. A value already in linkC's environment is merged into, not replaced. `browser` gives
    /// the user's own agent-browser server the session's shared-browser variables.
    func openCodeEnvironment(model: String?, browser: SharedBrowserLease? = nil) throws -> [String: String] {
        var env = AgentDescriptor.environment(for: .opencode, home: FileManager.default.homeDirectoryForCurrentUser)
        env[AgentDescriptor.openCodeConfigContentKey] = try MCPRegistrar.openCodeConfigContent(
            inherited: ProcessInfo.processInfo.environment[AgentDescriptor.openCodeConfigContentKey],
            binaryPath: MCPRegistrar.defaultBinaryPath(),
            model: model,
            browser: browser)
        return env
    }

    /// The OpenCode conversation a launch opens.
    struct OpenCodeConversationChoice: Equatable {
        /// The id passed to `--session`, to reopen a conversation OpenCode saved; nil for a new conversation,
        /// which OpenCode creates and names itself.
        let id: String?
        /// The free model the reopened conversation last ran on; nil when the conversation is new.
        let model: String?
        /// Why the user gets a new conversation instead of an earlier one; nil when they do not.
        let notice: String?
    }

    /// The ids of the OpenCode conversations a session or a manifest entry holds.
    func heldOpenCodeConversations() -> Set<String> {
        Set(store.sessions.filter { $0.agentKind == .opencode }.compactMap(\.claudeSessionId))
            .union(manifest.entries.filter { $0.agentKind == .opencode }.compactMap(\.claudeSessionId))
    }

    /// The conversation an OpenCode launch opens. A new session gets a new conversation, which OpenCode
    /// creates and names: `--session` with an id of linkC's own would create it, and OpenCode's free tier
    /// refuses a conversation created that way. A continue or a restore reopens `conversationId`, or without
    /// one the folder's newest conversation that no session or card holds, but only when that conversation
    /// last ran on a model linkC runs, a free one or Go's while Go is connected: OpenCode reopens a
    /// conversation on its own model, ahead of linkC's pin. Throws when OpenCode cannot say which
    /// conversations the folder has or which model one ran on, or the model lists cannot be read.
    func openCodeConversation(mode: LaunchMode, conversationId: String?, cwd: String) throws -> OpenCodeConversationChoice {
        guard mode != .new else {
            return OpenCodeConversationChoice(id: nil, model: nil, notice: nil)
        }
        let candidate: String
        if let conversationId, !conversationId.isEmpty {
            candidate = conversationId
        } else {
            let held = heldOpenCodeConversations()
            guard let newest = try openCodeConversations.conversations(cwd).first(where: { !held.contains($0.id) }) else {
                return OpenCodeConversationChoice(id: nil, model: nil,
                                                  notice: "OpenCode has no earlier conversation here, so it started a new one.")
            }
            candidate = newest.id
        }
        // A conversation OpenCode has not saved never got a message: there is nothing to reopen, and
        // `--session` would create it, which the free tier refuses. It opens as a new conversation.
        guard let model = try openCodeConversations.model(candidate, cwd) else {
            return OpenCodeConversationChoice(id: nil, model: nil, notice: nil)
        }
        if !OpenCodeFreeModels.isFree(model) {
            let goConnected = try openCodeGoConnected()
            guard OpenCodeGo.isUsable(model, goConnected: goConnected) else {
                return OpenCodeConversationChoice(
                    id: nil, model: nil,
                    notice: goConnected
                        ? "its last conversation ran on \(model), which linkC does not run, so OpenCode started a new one."
                        : "its last conversation ran on \(model), which is not free, so OpenCode started a new one.")
            }
        }
        return OpenCodeConversationChoice(id: candidate, model: model, notice: nil)
    }

    // MARK: - Learning a new conversation's id

    /// A new OpenCode conversation whose id linkC has yet to learn. OpenCode names it, and only once it
    /// has a message, so linkC asks `session list` after the session's first message.
    struct OpenCodeIdSearch {
        /// When the session's OpenCode started: its conversation is made after this.
        let launchedAt: Date
        /// Whether OpenCode has been given a message, so that the conversation exists to be found.
        var hasMessage = false
        /// The lookups that finished, whatever they found, and when the newest one began.
        var lookups = 0
        var lastLookupAt: Date?
        /// The `session list` in flight, read off the main actor.
        var lookup: Task<Void, Never>?
    }

    /// How long after one lookup the next may begin: each runs `opencode session list`.
    static let openCodeLookupRetry: TimeInterval = 5
    /// How many lookups a session gets in all, whatever they found.
    static let openCodeLookupLimit = 12

    /// For each session whose OpenCode has had a message and whose conversation id is not known yet, asks
    /// OpenCode for the folder's conversations. The one made since the launch that no other session or
    /// card holds is the session's. Several are not told apart, so none is taken: the id stays unknown,
    /// and a later continue or restore picks the folder's newest conversation nobody holds.
    func learnOpenCodeConversations() {
        for (sessionId, var search) in openCodeIdSearches {
            guard let session = store.session(id: sessionId), session.agentKind == .opencode,
                  session.state != .ended, session.claudeSessionId == nil else {
                openCodeIdSearches.removeValue(forKey: sessionId)?.lookup?.cancel()
                continue
            }
            switch session.state {
            case .working, .finished, .error:
                search.hasMessage = true
            case .starting, .ready, .waitingPermission, .waitingIdle, .ended:
                break
            }
            let due = search.lastLookupAt.map { now().timeIntervalSince($0) >= Self.openCodeLookupRetry } ?? true
            if search.hasMessage, search.lookup == nil, due {
                search.lastLookupAt = now()
                let reader = openCodeConversations
                let folder = session.cwd
                search.lookup = Task { [weak self] in
                    let listed = await Task.detached { Result { try reader.conversations(folder) } }.value
                    self?.finishOpenCodeLookup(sessionId: sessionId, listed)
                }
            }
            openCodeIdSearches[sessionId] = search
        }
    }

    private func finishOpenCodeLookup(sessionId: String, _ listed: Result<[OpenCodeConversation], Error>) {
        guard var search = openCodeIdSearches[sessionId], let session = store.session(id: sessionId) else { return }
        search.lookup = nil
        search.lookups += 1
        let who = "\(session.title) (\(session.cwd))"
        switch listed {
        case .failure(let error):
            NSLog("[linkC] %@: could not read OpenCode's conversations to learn the id of its new one — %@",
                  who, String(describing: error))
        case .success(let conversations):
            let held = heldOpenCodeConversations()
            let fresh = conversations.filter { $0.created >= search.launchedAt && !held.contains($0.id) }
            if fresh.count > 1 {
                NSLog("[linkC] %@: %d new OpenCode conversations could be its own (%@), so its id stays unknown",
                      who, fresh.count, fresh.map(\.id).joined(separator: ", "))
                openCodeIdSearches.removeValue(forKey: sessionId)
                return
            }
            if let conversation = fresh.first {
                store.bindConversation(conversation.id, toSession: sessionId)
                manifest.bindClaudeId(linkcId: sessionId, claudeSessionId: conversation.id)
                openCodeIdSearches.removeValue(forKey: sessionId)
                return
            }
        }
        if search.lookups >= Self.openCodeLookupLimit {
            NSLog("[linkC] %@: gave up learning the id of its new OpenCode conversation after %d lookups",
                  who, search.lookups)
            openCodeIdSearches.removeValue(forKey: sessionId)
            return
        }
        openCodeIdSearches[sessionId] = search
    }

    /// Test seam: wait for the lookups in flight.
    func settleOpenCodeLookupsForTests() async {
        for lookup in openCodeIdSearches.values.compactMap(\.lookup) {
            await lookup.value
        }
    }

    /// Says why an OpenCode session that was meant to continue got a new conversation, in the log
    /// and to the user.
    func tellOpenCodeStartedFresh(title: String, folder: String, reason: String) {
        NSLog("[linkC] %@ (%@): %@", title, folder, reason)
        notifications.postLocal(title: "linkC: OpenCode started a new conversation", body: "\(title): \(reason)")
    }
}
