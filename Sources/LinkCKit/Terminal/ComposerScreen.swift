import Foundation

/// What an agent's screen says about its prompt: where a text typed now would land.
enum ComposerScreen {
    enum Reading: Equatable {
        /// The prompt is on screen with nothing typed in it.
        case empty
        /// The prompt holds text someone typed.
        case draft
        /// A question or a picker has the keyboard.
        case menu
        /// Neither: a help or status screen, or Claude's shell mode.
        case noPrompt
        /// linkC cannot read this agent's prompt, or nothing is drawn yet.
        case unreadable
    }

    /// `plainRows` reads the same rows with the characters drawn dim left out: the example an empty prompt shows.
    static func read(_ rows: [String], plainRows: @escaping () -> [String], agent: AgentKind) -> Reading {
        guard !rows.isEmpty else { return .unreadable }
        switch agent {
        case .claude:
            switch RemoteControlScreen.input(in: rows, plainRows: plainRows) {
            case .empty: return .empty
            case .text: return .draft
            case .menu: return .menu
            case .unrecognized: return .noPrompt
            }
        case .codex: return codex(plainRows())
        case .opencode, .kilo: return openCode(rows)
        case .dsh: return dsh(rows)
        case .agy, .cursor, .grok, .freebuff, .crush, .shell:
            // Only a prompt drawn as Claude's is read: a box or rules around a pointer.
            switch RemoteControlScreen.input(in: rows, plainRows: plainRows) {
            case .empty: return .empty
            case .text: return .draft
            case .menu, .unrecognized: return .unreadable
            }
        }
    }

    /// How many rows at the bottom of Codex's screen its prompt row is looked for in: the footer, and a draft of
    /// a few lines. The rows above are the conversation, whose prompts open with the same pointer.
    private static let codexRows = 12

    /// Codex's prompt is the last row that opens with "›"; the options of a question open with it too, numbered.
    private static func codex(_ rows: [String]) -> Reading {
        guard let row = rows.suffix(codexRows).last(where: { $0.hasPrefix("›") }) else { return .unreadable }
        let text = row.dropFirst().trimmingCharacters(in: .whitespaces)
        if text.isEmpty || text.hasPrefix("Ask Codex to do anything") { return .empty }
        return text.range(of: #"^\d+[.)] "#, options: .regularExpression) == nil ? .draft : .menu
    }

    /// OpenCode's and Kilo's box, from its closing edge up: the agent and model, a blank row, then what is typed.
    private static func openCode(_ rows: [String]) -> Reading {
        guard let edge = rows.lastIndex(where: OpenCodeScreen.isInputBoxEdge), edge >= 3 else { return .unreadable }
        let row = rows[edge - 3]
        guard row.trimmingCharacters(in: .whitespaces).hasPrefix("┃") else { return .unreadable }
        let text = TerminalPreview.visibleText(row)
        return text.isEmpty || text.hasPrefix("Ask anything") ? .empty : .draft
    }

    /// The chat's prompt row holds what is typed; while a run is live there is none, and what is typed waits for
    /// the next one.
    private static func dsh(_ rows: [String]) -> Reading {
        guard let state = DshScreen.state(in: rows) else { return .unreadable }
        let prompt = DshMarkers.prompt.trimmingCharacters(in: .whitespaces)
        guard state == .idle, let row = rows.last(where: { $0.hasPrefix(prompt) }) else { return .empty }
        return row.dropFirst(prompt.count).allSatisfy(\.isWhitespace) ? .empty : .draft
    }
}
