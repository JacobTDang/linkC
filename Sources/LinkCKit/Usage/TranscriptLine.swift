import Foundation

/// One decoded transcript line — the single tolerant decode `AgentEvents` and
/// `ActivityEvents` share. They had drifted into near-verbatim private copies of this
/// scaffolding, and `UsageTracker` was paying a separate JSON decode for each; now a
/// line is decoded once and both consumers read the same shape. (`TranscriptUsage`
/// stays separate deliberately: it reads pricing-critical usage fields with its own
/// battle-tested parser, and folding it in would risk the cost figures for no reader.)
struct TranscriptLine {
    /// `user`, `assistant`, `attachment`, …
    let type: String?
    let uuid: String?
    let isSidechain: Bool
    let timestamp: Date?
    /// Why an assistant message stopped: `tool_use` goes on, `end_turn` hands over.
    let stopReason: String?
    let content: Content
    /// What the user wrote, when this line is a message of theirs: typed at the prompt, or sent while the agent worked.
    /// Nil for all that Claude Code writes in the user's name: tool results, commands and their output, summaries,
    /// notices and other agents' messages.
    let userPrompt: String?

    enum Content {
        case text(String)
        case blocks([Block])
    }

    struct Block {
        let type: String?
        let id: String?
        let name: String?
        let text: String?
        let input: Input?
        let toolUseId: String?
        /// tool_result content, string-or-block-array joined to one string.
        let resultText: String?
    }

    /// Decodes directly (no Raw twin): the two structs were field-identical, and the
    /// hand copy meant a new field could be added and silently dropped at runtime.
    struct Input: Decodable {
        let command: String?
        let filePath: String?
        let notebookPath: String?
        let description: String?
        let prompt: String?
        let task: String?
        let goal: String?
        let subagentType: String?

        enum CodingKeys: String, CodingKey {
            case command, description, prompt, task, goal
            case filePath = "file_path"
            case notebookPath = "notebook_path"
            case subagentType = "subagent_type"
        }

        var effectiveDescription: String? {
            if let description, !description.isEmpty { return description }
            if let prompt, !prompt.isEmpty { return prompt }
            if let task, !task.isEmpty { return task }
            if let goal, !goal.isEmpty { return goal }
            return nil
        }
    }

    /// Nil only for non-JSON. A missing message or content decodes as empty blocks;
    /// one malformed block is skipped alone (transcript shapes vary — the whole line's
    /// events must never die with one odd block).
    static func decode(_ line: String) -> TranscriptLine? {
        guard let data = line.data(using: .utf8),
              let raw = try? Self.decoder.decode(RawLine.self, from: data) else { return nil }
        let content: Content
        switch raw.message?.content {
        case .text(let text): content = .text(text)
        case .blocks(let blocks):
            content = .blocks(blocks.map {
                Block(
                    type: $0.type, id: $0.id, name: $0.name, text: $0.text,
                    input: $0.input,
                    toolUseId: $0.toolUseId,
                    resultText: $0.content?.joinedText
                )
            })
        case nil: content = .blocks([])
        }
        return TranscriptLine(
            type: raw.type,
            uuid: raw.uuid,
            isSidechain: raw.isSidechain ?? false,
            timestamp: raw.timestamp.flatMap(parseTimestamp),
            stopReason: raw.message?.stopReason,
            content: content,
            userPrompt: raw.userPrompt
        )
    }

    /// Formatters are hoisted: this runs per transcript line, and ISO8601DateFormatter's
    /// locale/calendar/timezone init is expensive to repeat.
    static func parseTimestamp(_ raw: String) -> Date? {
        formatters.date(from: raw)
    }

    /// ISO8601DateFormatter isn't Sendable, so the shared pair lives behind a lock —
    /// still far cheaper than constructing two formatters per transcript line.
    private static let formatters = FormatterBox()

    private final class FormatterBox: @unchecked Sendable {
        private let lock = NSLock()
        private let fractional: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            return f
        }()
        private let whole: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime]
            return f
        }()

        func date(from raw: String) -> Date? {
            lock.lock()
            defer { lock.unlock() }
            return fractional.date(from: raw) ?? whole.date(from: raw)
        }
    }

    private static let decoder = JSONDecoder()

    // MARK: - Raw shapes

    private struct RawLine: Decodable {
        let type: String?
        let uuid: String?
        let isSidechain: Bool?
        let isMeta: Bool?
        let isCompactSummary: Bool?
        let origin: Origin?
        let timestamp: String?
        let message: RawMessage?
        let attachment: Attachment?

        var userPrompt: String? {
            let content: RawContent?
            switch type {
            case "user":
                guard isMeta != true, isCompactSummary != true, origin?.isUser ?? true else { return nil }
                content = message?.content
            case "attachment":
                guard let attachment, attachment.type == "queued_command", attachment.commandMode == "prompt",
                      attachment.isMeta != true, attachment.origin?.isUser ?? true else { return nil }
                content = attachment.prompt
            default:
                return nil
            }
            let text: String
            switch content {
            case .text(let words): text = words
            case .blocks(let blocks):
                guard !blocks.contains(where: { $0.type == "tool_result" }) else { return nil }
                text = blocks.compactMap { $0.type == "text" ? $0.text : nil }.joined(separator: "\n")
            case nil: return nil
            }
            let start = text.drop { $0.isWhitespace }
            // `<command-name>`, `<bash-input>`, `<local-command-stdout>` and the like; a paste is the user's.
            let isTagged = start.first == "<" && !start.hasPrefix("<pasted_content")
                && start.wholeMatch(of: #/<[a-z][a-z-]*>.*/#.dotMatchesNewlines()) != nil
            return isTagged || start.hasPrefix("[Request interrupted") ? nil : text
        }
    }

    /// Who a message came from; older transcripts do not say.
    private struct Origin: Decodable {
        let kind: String?

        var isUser: Bool { kind == nil || kind == "human" }

        enum CodingKeys: CodingKey { case kind }

        init(from decoder: Decoder) throws {
            kind = try? decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .kind)
        }
    }

    private struct Attachment: Decodable {
        let type: String?
        let commandMode: String?
        let isMeta: Bool?
        let origin: Origin?
        let prompt: RawContent?
    }

    private struct RawMessage: Decodable {
        let content: RawContent?
        let stopReason: String?

        enum CodingKeys: String, CodingKey {
            case content
            case stopReason = "stop_reason"
        }
    }

    /// Content is a string OR a block array; blocks decode individually so one malformed
    /// block cannot erase the events beside it.
    private enum RawContent: Decodable {
        case text(String)
        case blocks([RawBlock])

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                self = .text(text)
            } else {
                let failables = (try? container.decode([FailableBlock].self)) ?? []
                self = .blocks(failables.compactMap(\.block))
            }
        }
    }

    /// Always decodes; `block` is nil when the element didn't match `RawBlock`. Wrapping
    /// each element keeps the array's decode cursor advancing past bad entries.
    private struct FailableBlock: Decodable {
        let block: RawBlock?

        init(from decoder: Decoder) throws {
            block = try? RawBlock(from: decoder)
        }
    }

    private struct RawBlock: Decodable {
        let type: String?
        let id: String?
        let name: String?
        let text: String?
        let input: Input?
        let toolUseId: String?
        let content: RawResultPayload?

        enum CodingKeys: String, CodingKey {
            case type, id, name, text, input, content
            case toolUseId = "tool_use_id"
        }
    }

    /// tool_result content: a block array in most transcripts, a bare string in some.
    private enum RawResultPayload: Decodable {
        case text(String)
        case blocks([RawResultContent])

        var joinedText: String {
            switch self {
            case .text(let string): return string
            case .blocks(let blocks): return blocks.compactMap(\.text).joined(separator: "\n")
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                self = .text(text)
            } else {
                self = .blocks(try container.decode([RawResultContent].self))
            }
        }
    }

    private struct RawResultContent: Decodable {
        let text: String?
    }
}
