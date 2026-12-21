import Foundation

/// Claude Code's Remote Control, read from a session's screen rows.
///
/// The texts and layout are those of the agent CLI's own code (v2.1.335). Connected, the transcript says
/// `/remote-control is active · Continue here, on your phone, or at <url>` and the footer wears a pill: `/rc
/// active` for the first five showings, then a bare `/rc`; `/rc connecting…`, `/rc reconnecting` and `/rc
/// failed` are the other states. A compact footer draws `rc`, which on a color terminal is the same for every
/// state. The first `/remote-control` asks first, in a panel titled "Remote Control" with the options "Enable
/// Remote Control" and "Never mind". Run on a connected session it opens a panel of "Disconnect this session",
/// an optional QR code item and "Continue", with the pointer on Continue.
public enum RemoteControlScreen {
    public enum Reading: Equatable, Sendable {
        /// The transcript says `/remote-control is active`, or the footer pill says it is.
        case connected
        /// The footer pill says it failed, or the conversation has one of the known reason lines. Carries the reason line.
        case failed(String)
        /// The first-use confirmation dialog.
        case dialog(Dialog)
        /// The footer pill says Remote Control is connecting or reconnecting.
        case connecting
        /// The panel a connected session opens for `/remote-control`.
        case statusPanel(StatusPanel)
        /// None of these is on screen.
        case nothing
    }

    /// The confirmation dialog's options, top to bottom.
    public struct Dialog: Equatable, Sendable {
        public let enableIndex: Int
        /// The digit in front of the Enable option, when the dialog numbers its options.
        public let enableNumber: Int?
        /// The option the pointer is on; nil when no option has one.
        public let highlightedIndex: Int?

        public init(enableIndex: Int, enableNumber: Int?, highlightedIndex: Int?) {
            self.enableIndex = enableIndex
            self.enableNumber = enableNumber
            self.highlightedIndex = highlightedIndex
        }
    }

    /// The panel's items, top to bottom: "Disconnect this session", an optional QR code item, "Continue".
    public struct StatusPanel: Equatable, Sendable {
        /// The item the pointer is on; nil when none shows one.
        public let highlightedIndex: Int?
        public let continueIndex: Int
        /// The reason line in the panel's body when the session is not connected after all.
        public let failure: String?

        public init(highlightedIndex: Int?, continueIndex: Int, failure: String?) {
            self.highlightedIndex = highlightedIndex
            self.continueIndex = continueIndex
            self.failure = failure
        }
    }

    /// What the bottom of the screen offers a typed command.
    public enum Input: Equatable, Sendable {
        /// The composer is on screen with nothing in it.
        case empty
        /// The composer is on screen holding text: a draft. With the plain rows given, the example the empty box
        /// shows dimmed is not text.
        case text
        /// No composer, and option rows near the bottom: a picker or a dialog stands where it was.
        case menu
        /// Neither a composer nor option rows: a help or status screen, or bash mode. Nothing to type a command into.
        case unrecognized
    }

    /// How many rows at the bottom of the screen the footer pill is looked for in when no composer box is on screen:
    /// its line, and a second line or the input box above it.
    private static let footerRows = 3
    /// How many rows at the bottom of the screen a reason line, the dialog or the panel is looked for in.
    private static let recentRows = 20
    /// The most rows a dialog or panel leaves under its last option: its hint, and the wrapped end of the last
    /// description. Never an input box.
    private static let rowsUnderDialog = 5
    /// The most items the panel has: Disconnect, the QR code item and Continue.
    private static let panelItems = 3
    /// How far above the panel's first item its title is looked for.
    private static let panelBodyRows = 8

    /// What the known reason lines open with, with straight apostrophes. A narrow terminal wraps the rest.
    private static let reasonOpenings = [
        "Remote Control requires",
        "Remote Control is disabled by your organization",
        "Remote Control is only available",
        "Remote Control is not available",
        "Remote Control needs",
        "Remote Control stopped",
        "Remote Control could not",
        "Remote Control was turned off",
        "Remote Control server rejected",
        "Remote Control disconnected",
        "Remote Control isn't connected",
        "Remote Control not started here",
        "Run /remote-control to retry",
    ]
    /// Text a reason line carries after a label of its own.
    private static let reasonPhrases = ["disabled after repeated failures"]
    /// A row that is only this is a reason: it is also what the agent's MCP client says of any server.
    private static let reasonRows = ["Not connected"]

    /// The footer pill's texts, with their compact forms.
    private static let pillLabels: [(label: String, state: Pill)] = [
        ("/rc connecting…", .connecting), ("/rc reconnecting", .connecting), ("/rc active", .active), ("/rc failed", .failed),
        ("rc connecting…", .connecting), ("rc reconnecting", .connecting), ("rc failed", .failed),
    ]
    /// The active pill once its badge has been shown five times.
    private static let barePill = "/rc"
    /// The transcript line that opens the CLI's report of a connection.
    private static let connectedLine = "/remote-control is active"

    private enum Pill { case active, connecting, failed }

    private static let pointers: Set<Character> = ["❯", "›", ">", "▶", "→"]
    private static let enableLabel = "Enable Remote Control"
    private static let neverMindLabel = "never mind"
    private static let disconnectLabel = "Disconnect this session"
    private static let continueLabel = "Continue"
    private static let panelTitle = "Remote Control"

    public static func read(_ rows: [String]) -> Reading {
        let texts = rows.map(TerminalPreview.visibleText).filter { !$0.isEmpty }
        let recent = Array(rows.suffix(recentRows))
        let composer = composerBox(in: recent)
        // A dialog or panel stands where the composer was: with the composer on screen, lines that look like one are
        // the conversation's, whatever the user's draft says.
        if composer == nil {
            if let dialog = dialog(in: texts) { return .dialog(dialog) }
            if let panel = statusPanel(in: texts) { return .statusPanel(panel) }
        }
        let reason = reasonLine(in: texts)
        switch pill(in: footer(under: composer, in: recent) ?? Array(texts.suffix(footerRows))) {
        case .active: return .connected
        case .connecting: return .connecting
        case .failed: return .failed(reason ?? "Remote Control failed: the footer says /rc failed and no reason line is on screen")
        case nil:
            // No pill is visible: the transcript's record of the connection is all there is.
            if texts.suffix(recentRows).contains(where: { $0.hasPrefix(connectedLine) }) { return .connected }
            return reason.map { .failed($0) } ?? .nothing
        }
    }

    /// The rows under the composer's box, however many a status line makes of them: nil with no box on screen.
    private static func footer(under composer: Range<Int>?, in recent: [String]) -> [String]? {
        guard let composer else { return nil }
        return recent[(composer.upperBound + 1)...].map(TerminalPreview.visibleText).filter { !$0.isEmpty }
    }

    // MARK: - The composer

    /// What the bottom of the screen offers a typed command: the composer, empty or holding text, or option rows
    /// where it was. Option rows above a composer are output.
    ///
    /// `plainRows` reads the same rows with the characters drawn dim left out (the example the empty box shows), and
    /// is asked whenever a composer is on screen: the rows draw a character outside the basic plane, or a cluster,
    /// as a blank, so only the plain reading can say the composer is empty. What is left is what someone typed. When
    /// its rows do not line up with `rows`, the composer is taken to hold a draft.
    public static func input(in rows: [String], plainRows: (() -> [String])? = nil) -> Input {
        let recent = Array(rows.suffix(recentRows))
        if let composer = composerBox(in: recent) {
            var text = composerText(of: composer, in: recent)
            if let plainRows {
                let plain = plainRows()
                guard plain.count == rows.count else {
                    NSLog("[linkC] the screen has %ld rows and its plain reading %ld — the prompt is taken for a draft",
                          rows.count, plain.count)
                    return .text
                }
                text = composerText(of: composer, in: Array(plain.suffix(recentRows)))
            }
            // A question can open under the composer, which stays on screen: the keyboard is the question's.
            let under = recent[(composer.upperBound + 1)...].map { OptionRow(TerminalPreview.visibleText($0)) }
            if under.contains(where: { $0.hasPointer && $0.number != nil }) { return .menu }
            return text.isEmpty || text == queueHint ? .empty : .text
        }
        let options = recent.map(TerminalPreview.visibleText).filter { !$0.isEmpty }.contains(where: isOptionRow)
        return options ? .menu : .unrecognized
    }

    /// The rows between the two border lines of the prompt box, whose first row opens with the prompt pointer: the
    /// bottom-most such box in `recent`, wherever it sits above the footer and the status rows, and however tall a
    /// long draft has made it. That row is the composer's, whatever it says after the pointer: a draft that opens
    /// with `1.` is a draft, not an option.
    private static func composerBox(in recent: [String]) -> Range<Int>? {
        let edges = recent.indices.filter { isEdge(recent[$0]) || isTitledEdge(recent[$0]) }
        guard edges.count >= 2 else { return nil }
        for index in stride(from: edges.count - 1, to: 0, by: -1) where isEdge(recent[edges[index]]) {
            let body = (edges[index - 1] + 1)..<edges[index]
            guard !body.isEmpty,
                  TerminalPreview.visibleText(recent[body.lowerBound]).first.map(pointers.contains) == true else { continue }
            return body
        }
        return nil
    }

    /// What the composer's rows hold after the pointer, on one line.
    private static func composerText(of body: Range<Int>, in rows: [String]) -> String {
        guard rows.indices.contains(body.upperBound - 1) else { return "" }
        let lines = rows[body].map(TerminalPreview.visibleText)
        let first = lines[0].drop { pointers.contains($0) }.trimmingCharacters(in: .whitespaces)
        return ([first] + lines.dropFirst()).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// A row of a box's top or bottom border, or a rule: horizontal lines and nothing else. A row that is only
    /// the box's side bars is part of its body.
    private static func isEdge(_ row: String) -> Bool {
        TerminalPreview.visibleText(row).isEmpty && row.unicodeScalars.contains { lines.contains($0.value) }
    }

    /// A top border that carries the session's name: `──── release-work ─`. Lines at both ends, text between.
    private static func isTitledEdge(_ row: String) -> Bool {
        let scalars = Array(row.trimmingCharacters(in: .whitespaces).unicodeScalars)
        let corners: Set<UInt32> = [0x250C, 0x2510, 0x256D, 0x256E]
        guard let first = scalars.first, let last = scalars.last, scalars.count > 4 else { return false }
        return (lines.contains(first.value) || corners.contains(first.value)) && lines.contains(scalars[1].value)
            && (lines.contains(last.value) || corners.contains(last.value))
    }

    /// The horizontal lines a border is drawn with.
    private static let lines: Set<UInt32> = [0x2500, 0x2501, 0x2550]

    /// What an empty composer says while messages wait in the CLI's queue.
    private static let queueHint = "Press up to edit queued messages"

    private static func isOptionRow(_ text: String) -> Bool {
        let row = OptionRow(text)
        return row.hasPointer || row.number != nil
    }

    /// A row of the composer, or of any prompt: the pointer with nothing after it, or with the user's words.
    private static func isComposerRow(_ text: String) -> Bool {
        if TerminalPreview.isPromptRow(text) { return true }
        let row = OptionRow(text)
        return row.hasPointer && row.number == nil
    }

    // MARK: - The footer pill

    /// The state the footer's pill shows, from the bottom of `footer` up.
    private static func pill(in footer: [String]) -> Pill? {
        for text in footer.reversed() {
            for (label, state) in pillLabels where isPill(label, endingRow: text) { return state }
            if isPill(barePill, endingRow: text) { return .active }
        }
        return nil
    }

    /// A pill is the last thing on its footer line, after the gap that separates it from the hints on the left, or
    /// alone. The same words closing a sentence in the conversation are not one, and neither is a bare `/rc` in a
    /// sentence.
    private static func isPill(_ label: String, endingRow text: String) -> Bool {
        guard text.hasSuffix(label) else { return false }
        let before = text.dropLast(label.count)
        return before.isEmpty || before.hasSuffix("  ")
    }

    // MARK: - Reason lines

    /// The newest row that is a known reason, with the glyph the CLI leads it with removed. A row led by the
    /// pointer of the user's own message or composer is theirs, not the CLI's.
    private static func reasonLine(in texts: [String]) -> String? {
        reasonLine(inRows: texts.suffix(recentRows))
    }

    private static func reasonLine(inRows rows: ArraySlice<String>) -> String? {
        for text in rows.reversed() where !(text.first.map(pointers.contains) ?? false) {
            let line = String(text.drop { !$0.isLetter && $0 != "/" })
            let straight = line.replacingOccurrences(of: "’", with: "'")
            if reasonOpenings.contains(where: straight.hasPrefix)
                || reasonPhrases.contains(where: straight.contains)
                || reasonRows.contains(straight) { return line }
        }
        return nil
    }

    // MARK: - The dialog and the panel

    /// A row of options: the pointer in front of it, the digit, and what it says.
    private struct OptionRow {
        let hasPointer: Bool
        let number: Int?
        let label: String

        init(_ text: String) {
            var rest = Substring(text)
            hasPointer = rest.first.map(pointers.contains) ?? false
            if hasPointer { rest = rest.dropFirst().drop(while: \.isWhitespace) }
            let digits = rest.prefix(while: \.isNumber)
            if !digits.isEmpty, let mark = rest.dropFirst(digits.count).first, mark == "." || mark == ")" {
                number = Int(digits)
                rest = rest.dropFirst(digits.count + 1).drop(while: \.isWhitespace)
            } else {
                number = nil
            }
            label = String(rest)
        }
    }

    /// Whether the rows under `index` are only a dialog's hint: a live session printing the same options
    /// has its input box under them, empty or holding the user's draft.
    private static func ownsTheBottom(_ texts: [String], below index: Int) -> Bool {
        let below = texts[(index + 1)...]
        return below.count <= rowsUnderDialog && !below.contains(where: isComposerRow)
    }

    private static func dialog(in texts: [String]) -> Dialog? {
        let recent = Array(texts.suffix(recentRows))
        let options = recent.map(OptionRow.init)
        guard let enable = options.lastIndex(where: { $0.label.hasPrefix(enableLabel) }),
              let neverMind = options.lastIndex(where: { $0.label.lowercased().hasPrefix(neverMindLabel) }),
              ownsTheBottom(recent, below: max(enable, neverMind)) else { return nil }
        let ordered = [enable, neverMind].sorted()
        return Dialog(
            enableIndex: ordered.firstIndex(of: enable) ?? 0,
            enableNumber: options[enable].number,
            highlightedIndex: ordered.firstIndex { options[$0].hasPointer })
    }

    /// The panel `/remote-control` opens on a connected session. Its items are rows of their own, so the
    /// rows from Disconnect to Continue are the items, and a pointer on one of them is the highlight.
    private static func statusPanel(in texts: [String]) -> StatusPanel? {
        let recent = Array(texts.suffix(recentRows))
        let rows = recent.map(OptionRow.init)
        guard let disconnect = rows.lastIndex(where: { $0.label.hasPrefix(disconnectLabel) }),
              let next = rows[disconnect...].prefix(panelItems).firstIndex(where: { $0.label == continueLabel }),
              ownsTheBottom(recent, below: next) else { return nil }
        let items = rows[disconnect...next]
        let body = recent[..<disconnect].suffix(panelBodyRows)
        let title = body.lastIndex { $0 == panelTitle }
        return StatusPanel(
            highlightedIndex: items.firstIndex { $0.hasPointer }.map { $0 - disconnect },
            continueIndex: next - disconnect,
            failure: title.flatMap { reasonLine(inRows: recent[($0 + 1)..<disconnect]) })
    }
}
