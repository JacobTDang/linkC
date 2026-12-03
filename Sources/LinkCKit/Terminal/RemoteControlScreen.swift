import Foundation

/// Claude Code's Remote Control, read from a session's screen rows.
///
/// While a session is connected its footer shows `/rc active`; after a failure it shows `/rc failed` and the
/// conversation gets a reason line. The first `/remote-control` asks first, in a dialog with the options
/// "Enable Remote Control" and "Never mind". Run on a session that is already connected it opens a status
/// panel that waits for a key. The footer is hidden when the terminal is too narrow.
///
/// The docs name those texts but give neither the dialog's wording, nor which option starts highlighted, nor
/// the panel's layout, so the dialog is read by its two options and the pointer in front of one, and the
/// panel by its Disconnect option (`Fixtures/claude-remote-control-*.txt`).
public enum RemoteControlScreen {
    public enum Reading: Equatable, Sendable {
        /// The footer says `/rc active`.
        case connected
        /// The footer says `/rc failed`, or the conversation has one of the known reason lines. Carries the reason line.
        case failed(String)
        /// The first-use confirmation dialog.
        case dialog(Dialog)
        /// The panel a connected session opens for `/remote-control`.
        case statusPanel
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
        public let optionCount: Int

        public init(enableIndex: Int, enableNumber: Int?, highlightedIndex: Int?, optionCount: Int) {
            self.enableIndex = enableIndex
            self.enableNumber = enableNumber
            self.highlightedIndex = highlightedIndex
            self.optionCount = optionCount
        }
    }

    /// How many rows at the bottom of the screen the footer is looked for in.
    private static let footerRows = 4
    /// How many rows at the bottom of the screen a reason line, the dialog or the panel is looked for in.
    private static let recentRows = 20
    /// The most rows a dialog or panel leaves under its last option: its hint, and no input box.
    private static let rowsUnderDialog = 3

    /// What the known reason lines open with, with straight apostrophes. A narrow terminal wraps the rest.
    private static let reasonOpenings = [
        "Remote Control requires",
        "/remote-control requires",
        "Remote Control is disabled by your organization",
        "Remote Control is only available when using",
        "Remote Control didn't finish connecting",
        "Remote Control isn't connected",
    ]

    private static let pointers: Set<Character> = ["❯", "›", ">", "▶", "→"]
    private static let enableLabel = "Enable Remote Control"
    private static let neverMindLabel = "never mind"
    private static let disconnectLabel = "disconnect"

    public static func read(_ rows: [String]) -> Reading {
        let texts = rows.map(TerminalPreview.visibleText).filter { !$0.isEmpty }
        if let dialog = dialog(in: texts) { return .dialog(dialog) }
        if isStatusPanel(texts) { return .statusPanel }
        let footer = texts.suffix(footerRows)
        if footer.contains(where: { $0.contains("/rc active") }) { return .connected }
        let reason = reasonLine(in: texts)
        if footer.contains(where: { $0.contains("/rc failed") }) {
            return .failed(reason ?? "Remote Control failed: the footer says /rc failed and no reason line is on screen")
        }
        return reason.map { .failed($0) } ?? .nothing
    }

    // MARK: - Reason lines

    /// The newest row that opens with a known reason, with the glyph the CLI leads it with removed.
    private static func reasonLine(in texts: [String]) -> String? {
        for text in texts.suffix(recentRows).reversed() {
            let line = String(text.drop { !$0.isLetter && $0 != "/" })
            let straight = line.replacingOccurrences(of: "’", with: "'")
            if reasonOpenings.contains(where: straight.hasPrefix) { return line }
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
    /// has its input box under them.
    private static func ownsTheBottom(_ texts: [String], below index: Int) -> Bool {
        let below = texts[(index + 1)...]
        return below.count <= rowsUnderDialog && !below.contains(where: TerminalPreview.isPromptRow)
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
            highlightedIndex: ordered.firstIndex { options[$0].hasPointer },
            optionCount: ordered.count)
    }

    private static func isStatusPanel(_ texts: [String]) -> Bool {
        let recent = Array(texts.suffix(recentRows))
        guard let disconnect = recent.lastIndex(where: { OptionRow($0).label.lowercased().hasPrefix(disconnectLabel) }),
              recent[..<disconnect].contains(where: { $0.contains("Remote Control") }) else { return false }
        return ownsTheBottom(recent, below: disconnect)
    }
}
