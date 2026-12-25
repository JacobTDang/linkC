import Foundation

/// The user's messages on a full-screen Claude Code: each one that shows, and while the conversation is scrolled up
/// the header in the top row, which names the last one above it.
struct PromptScreen: Equatable {
    struct Prompt: Equatable {
        let row: Int
        let text: String
    }

    /// Top to bottom, down to the box the user types in.
    let prompts: [Prompt]
    /// Tells this screen from one scrolled elsewhere that shows the same prompts.
    private let fingerprint: Int

    /// `rows` is every row of the screen, blank ones too.
    init(rows: [String]) {
        var prompts: [Prompt] = []
        var hasher = Hasher()
        for (row, line) in rows.enumerated() {
            if line.hasPrefix("─") { break }
            hasher.combine(line)
            guard line.hasPrefix("❯ ") else { continue }
            var text = PromptMark.withoutPasteTags(String(line.dropFirst(2)))
            // A message that starts with a paste has nothing but the paste's tag on its first row.
            if text.allSatisfy(\.isWhitespace), rows.indices.contains(row + 1) {
                text = String(rows[row + 1].trimmingPrefix { $0.isWhitespace })
            }
            prompts.append(Prompt(row: row, text: text))
        }
        self.prompts = prompts
        fingerprint = hasher.finalize()
    }

    /// The columns the conversation has on a screen of `rows` and `columns`: those left of the line that a side pane, such
    /// as a file tree, draws down every row above the input box.
    static func conversationWidth(rows: Int, columns: Int, cell: (_ row: Int, _ column: Int) -> Character) -> Int {
        let end = (0..<rows).first { cell($0, 0) == "─" } ?? rows
        guard end > 1 else { return columns }
        return (columns / 4..<columns).first { column in
            (0..<end).allSatisfy { "│┃▏▎".contains(cell($0, column)) }
        } ?? columns
    }

    /// The marks `text` can be: the header holds a message on one row, cut with …, and a message in the conversation
    /// starts with its first row, wrapped at the edge.
    static func candidates(for text: String, in marks: [PromptMark], columns: Int) -> [Int] {
        let shown = PromptMark.key(text)
        let bare = shown.hasSuffix("…") ? String(shown.dropLast()) : shown
        guard !bare.isEmpty else { return [] }
        let exact = marks.indices.filter { marks[$0].key == shown || marks[$0].firstRowKey == shown }
        guard exact.isEmpty, bare != shown || text.count >= columns / 2 else { return exact }
        return marks.indices.filter { marks[$0].key.hasPrefix(bare) }
    }

    /// The mark the screen is at: the first prompt that is one, told from others with the same words by the prompts
    /// after it, then by how near `last` it is. At the end of the conversation, where no header covers the top row, it is
    /// the last that shows. Nil when none does.
    func current(in marks: [PromptMark], columns: Int, last: Int?) -> Int? {
        let known = prompts.map { Self.candidates(for: $0.text, in: marks, columns: columns) }.filter { !$0.isEmpty }
        guard let first = known.first else { return nil }
        let scored = first.map { start in
            (index: start, follows: zip(known.dropFirst(), 1...).prefix { $0.contains(start + $1) }.count)
        }
        let most = scored.map(\.follows).max()
        let best = scored.filter { $0.follows == most }.map(\.index)
        guard let top = best.min(by: { abs($0 - (last ?? marks.count)) < abs($1 - (last ?? marks.count)) }) else { return nil }
        guard prompts.first?.row != 0, top > 0 else { return top }
        return known.last?.min { abs($0 - (top + known.count - 1)) < abs($1 - (top + known.count - 1)) }
    }
}
