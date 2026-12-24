import Foundation

/// The question Claude Code puts up when `/cd` goes to a folder its session has not worked in. No hook tells of it, so
/// it is read off the screen.
///
/// Only the plain question is one. Claude Code says more when there is more to know (the folder's settings run commands,
/// a yes trusts a whole repository, the command came from a link), and then the answer is the user's.
struct DirectoryMovePrompt: Equatable {
    let folder: String
    /// Whether the highlight is on "Yes, move here"; it starts on "No, stay put".
    let isOnYes: Bool

    private static let title = "Moving to a new directory:"
    private static let question = squeezed("""
        This session hasn't worked here before. Is this a directory you created or one you trust? \
        Claude Code'll be able to read, edit, and execute files here. \
        Files here can run code and change settings without asking. \
        Learn more: https://code.claude.com/docs/en/permissions
        """)

    /// Nil when `rows`, a screen's non-blank rows, do not end in that question about a folder that is there.
    init?(rows: [String]) {
        let rows = rows.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let title = rows.lastIndex(of: Self.title) else { return nil }
        let below = rows[(title + 1)...]
        guard let question = below.firstIndex(where: { $0.hasPrefix("This session") }),
              let no = below.firstIndex(where: { $0.hasSuffix("No, stay put") }), question < no,
              // Under the options only the line that names the keys. An input box there means the question is old text.
              rows.count == no + 3, rows[no + 2].hasPrefix("enter to confirm"),
              Self.squeezed(rows[question..<no].joined()) == Self.question else { return nil }
        switch (rows[no], rows[no + 1]) {
        case ("❯ No, stay put", "Yes, move here"): isOnYes = false
        case ("No, stay put", "❯ Yes, move here"): isOnYes = true
        default: return nil
        }
        // A long path takes more than one row. Words between it and the question make it no folder.
        folder = rows[(title + 1)..<question].joined()
        var isFolder: ObjCBool = false
        guard folder.hasPrefix("/"), FileManager.default.fileExists(atPath: folder, isDirectory: &isFolder), isFolder.boolValue else {
            return nil
        }
    }

    /// Rows break anywhere, by the terminal's width.
    private static func squeezed(_ text: String) -> String {
        text.replacing("’", with: "'").filter { !$0.isWhitespace }
    }
}
