import Foundation

/// A subagent a session runs now, as its agent's own files record it: the parent is the session it is listed
/// under, never a guess.
public struct SessionSubagent: Equatable, Sendable, Identifiable {
    /// The spawning tool call (Claude) or the agent's own thread (Codex).
    public let id: String
    /// The name the agent goes by, when it has one: a Claude teammate's, a Codex agent's nickname.
    public let name: String?
    /// What it was started for.
    public let title: String
    /// Its agent type or role, such as `cinematographer`, when it was started with one.
    public let type: String?
    /// The step it is on, when its files say.
    public let step: String?
    public let startedAt: Date
    /// When its own transcript was last written; nil before it has one.
    public let activeAt: Date?

    public init(id: String, name: String?, title: String, type: String?, step: String?, startedAt: Date, activeAt: Date?) {
        self.id = id
        self.name = name
        self.title = title
        self.type = type
        self.step = step
        self.startedAt = startedAt
        self.activeAt = activeAt
    }

    /// The moment it stops counting as running without another sign of life.
    var staleAt: Date { (activeAt ?? startedAt).addingTimeInterval(UsageTracker.subagentStaleAfter) }
}

/// What one line of a teammate's own transcript says about its turn.
enum TeammateTurn: Equatable {
    case active
    case ended(Date)

    private static let finalStops: Set<String> = ["end_turn", "stop_sequence", "max_tokens", "refusal"]
    private static let interrupted = "[Request interrupted"

    /// Nil for a line that says nothing of the turn: an attachment, a line with no message.
    static func of(_ line: TranscriptLine) -> TeammateTurn? {
        guard let at = line.timestamp else { return nil }
        let texts: [String]
        switch line.content {
        case .text(let text): texts = [text]
        case .blocks(let blocks):
            guard !blocks.isEmpty else { return nil }
            texts = blocks.compactMap(\.text)
        }
        switch line.type {
        case "assistant": return line.stopReason.map(finalStops.contains) == true ? .ended(at) : .active
        case "user": return texts.contains { $0.hasPrefix(interrupted) } ? .ended(at) : .active
        default: return nil
        }
    }
}
