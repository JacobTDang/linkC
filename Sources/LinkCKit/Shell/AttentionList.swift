import Foundation

/// One session in the left column's attention list.
public struct AttentionItem: Equatable, Sendable, Identifiable {
    public let id: String
    public let title: String
    /// The project's folder name.
    public let project: String
    public let status: TUIStatus
    /// A usage limit's retry wait ("retry 2h"); nil for anything else.
    public let trailing: String?
}

/// Every session that wants you, across projects: needs you first, then errors, then usage limits, each
/// oldest first. Pure: every input is a value.
public enum AttentionList {
    public struct Input: Equatable, Sendable {
        public let id: String
        public let title: String
        public let project: String
        public let state: SessionState
        public let tone: SessionRowStatus.Tone
        /// Set when the session's error is a usage limit: the words for when it can retry.
        public let limitRetry: String?
        /// When the session entered its state.
        public let since: Date

        public init(id: String, title: String, project: String, state: SessionState, tone: SessionRowStatus.Tone,
                    limitRetry: String?, since: Date) {
            self.id = id
            self.title = title
            self.project = project
            self.state = state
            self.tone = tone
            self.limitRetry = limitRetry
            self.since = since
        }

        /// A terminal whose agent waits on you, as a session needing permission; nil for any other.
        public init?(terminal row: ShellRow, project: String) {
            guard row.runningAgent != nil, let activity = row.agentActivity,
                  activity.state == .waiting else { return nil }
            self.init(id: row.id, title: row.displayTitle, project: project, state: .waitingPermission,
                      tone: .attention, limitRetry: nil, since: activity.since)
        }
    }

    /// `lastSeen` is when each session was last looked at (`SessionAttention.lastSeen`). Whatever has
    /// been looked at since its state began leaves the list, whatever its kind, and comes back only
    /// when its state changes again: a new limit, a new permission prompt.
    public static func build(_ inputs: [Input], lastSeen: [String: Date] = [:]) -> [AttentionItem] {
        let ranked = inputs.compactMap { input -> (rank: Int, since: Date, item: AttentionItem)? in
            if let seen = lastSeen[input.id], seen >= input.since { return nil }
            let status = TUIGlyph.session(state: input.state, tone: input.tone, limited: input.limitRetry != nil)
            let rank: Int
            switch status {
            case .needsYou: rank = 0
            case .error: rank = 1
            case .limited: rank = 2
            default: return nil
            }
            let item = AttentionItem(id: input.id, title: input.title, project: input.project, status: status,
                                     trailing: status == .limited ? input.limitRetry : nil)
            return (rank, input.since, item)
        }
        return ranked.sorted { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.since != b.since { return a.since < b.since }
            return a.item.id < b.item.id
        }.map(\.item)
    }
}
