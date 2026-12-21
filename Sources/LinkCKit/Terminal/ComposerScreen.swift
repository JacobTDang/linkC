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
            if asks(rows, agent: agent) { return .menu }
            // Only a prompt drawn as Claude's is read: a box or rules around a pointer.
            switch RemoteControlScreen.input(in: rows, plainRows: plainRows) {
            case .empty: return .empty
            case .text: return .draft
            case .menu, .unrecognized: return isNumberedChoice(rows) ? .menu : .unreadable
            }
        }
    }

    /// Whether Crush or Freebuff shows a question of its own.
    private static func asks(_ rows: [String], agent: AgentKind) -> Bool {
        switch agent {
        case .crush:
            let state = CrushScreen.state(in: rows)
            return state == .waitingPermission || state == .needsSetup
        case .freebuff: return FreebuffScreen.isWaitingForUser(in: rows)
        default: return false
        }
    }

    /// Whether a pointer stands on a numbered option. Numbers alone are any list.
    private static func isNumberedChoice(_ rows: [String]) -> Bool {
        rows.map(TerminalPreview.visibleText).contains {
            $0.range(of: #"^[❯›>▶→]\s*\d+[.)] "#, options: .regularExpression) != nil
        }
    }

    /// Codex's prompt is the last row that opens with "›", however far a long draft has pushed it up; the options
    /// of a question open with it too, numbered.
    private static func codex(_ rows: [String]) -> Reading {
        guard let row = rows.last(where: { $0.hasPrefix("›") }) else { return .unreadable }
        let text = row.dropFirst().trimmingCharacters(in: .whitespaces)
        if text.isEmpty || text.hasPrefix("Ask Codex to do anything") { return .empty }
        return text.range(of: #"^\d+[.)] "#, options: .regularExpression) == nil ? .draft : .menu
    }

    /// OpenCode's and Kilo's box, from its closing edge up: the agent and model, a blank row, what is typed, and a
    /// blank row. A question takes the box's place, so with no box there is nothing to type into.
    private static func openCode(_ rows: [String]) -> Reading {
        guard let (edge, columns) = openCodeEdge(in: rows), edge >= 4 else { return .noPrompt }
        // The rows are cut to the box: a wide screen has a side column next to it.
        let typed = { (row: String) in TerminalPreview.visibleText(String(row.dropFirst(columns.lowerBound).prefix(columns.count))) }
        let text = typed(rows[edge - 3])
        if text.hasPrefix("Ask anything") { return .empty }
        // An empty box is blank there and above. A draft that ends with a line break has its text one row up.
        let above = rows[edge - 4]
        let inBox = above.dropFirst(columns.lowerBound).first == "┃"
        return text.isEmpty && !(inBox && !typed(above).isEmpty) ? .empty : .draft
    }

    /// The last row that closes a box, "╹" and a run of "▀", and the columns the box takes.
    private static func openCodeEdge(in rows: [String]) -> (index: Int, columns: Range<Int>)? {
        for (index, row) in rows.enumerated().reversed() {
            let left = row.prefix(while: \.isWhitespace).count
            let edge = row.dropFirst(left)
            let width = edge.dropFirst().prefix(while: { $0 == "▀" }).count
            if edge.first == "╹", width >= 8 { return (index, left..<(left + 1 + width)) }
        }
        return nil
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
