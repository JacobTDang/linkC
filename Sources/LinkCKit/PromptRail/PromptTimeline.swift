import Foundation

/// One message the user sent in a conversation, as the rail beside its terminal marks it.
public struct PromptMark: Identifiable, Equatable, Sendable {
    /// The transcript line's id.
    public let id: String
    /// What the user wrote, cut to what a preview and a match need.
    public let text: String
    /// The last thing the agent said before the next message; nil while it has said nothing.
    public var reply: String?
    /// The whole text and its first row, as `key` makes them: worked out once, as every look at the screen compares them.
    let key: String
    let firstRowKey: String

    public init(id: String, text: String, reply: String?) {
        self.id = id
        self.text = text
        self.reply = reply
        key = Self.key(text)
        firstRowKey = Self.key(String(text.prefix { !$0.isNewline }))
    }

    var firstRow: String { String(text.prefix { !$0.isNewline }) }

    /// The text without what the screen draws in another way: spaces, line breaks and Markdown's marks.
    static func key(_ text: String) -> String {
        // A wide character's second cell reads as a null.
        String(withoutPasteTags(text).filter { !$0.isWhitespace && $0 != "*" && $0 != "`" && $0 != "_" && $0 != "\0" })
    }

    /// Claude Code marks what was pasted with tags. The header can cut one short.
    static func withoutPasteTags(_ text: String) -> String {
        text.contains("<") ? text.replacing(#/</?pasted_con[^>…]*>?/#, with: "") : text
    }
}

/// The user's messages in a transcript, oldest first, gathered line by line.
struct PromptTimeline: Equatable, Sendable {
    /// A conversation runs to thousands of messages, some with whole files pasted in.
    private static let kept = 400

    private(set) var marks: [PromptMark] = []
    /// What the agent said before the first message read: the end of an earlier message's answer.
    private var opening: String?
    private var ids: Set<String> = []

    /// Takes in the next line. Whether that changed anything.
    @discardableResult
    mutating func add(_ line: TranscriptLine) -> Bool {
        guard !line.isSidechain else { return false }
        if let prompt = line.userPrompt, let id = line.uuid {
            let text = Self.words(of: prompt)
            guard !text.isEmpty, ids.insert(id).inserted else { return false }
            marks.append(PromptMark(id: id, text: text, reply: nil))
            return true
        } else if line.type == "assistant", case .blocks(let blocks) = line.content,
                  let said = blocks.last(where: { $0.type == "text" })?.text.map(Self.trimmed), !said.isEmpty {
            if marks.isEmpty { opening = said } else { marks[marks.count - 1].reply = said }
            return true
        }
        return false
    }

    /// Puts what an earlier part of the same transcript held in front.
    mutating func prepend(_ earlier: PromptTimeline) {
        var front = earlier.marks.filter { !ids.contains($0.id) }
        if let opening, !front.isEmpty { front[front.count - 1].reply = opening }
        opening = front.isEmpty ? opening : earlier.opening
        ids.formUnion(front.map(\.id))
        marks = front + marks
    }

    private static func words(of prompt: String) -> String {
        trimmed(PromptMark.withoutPasteTags(prompt))
    }

    private static func trimmed(_ text: String) -> String {
        String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(kept))
    }
}
