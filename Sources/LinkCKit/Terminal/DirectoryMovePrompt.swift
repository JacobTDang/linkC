import Foundation

/// The question Claude Code puts up when `/cd` goes to a folder its session has not worked in. No hook tells of it, so
/// it is read off the screen.
struct DirectoryMovePrompt: Equatable {
    let folder: String
    /// Whether the highlight is on yes; it starts on "No, stay put".
    let isOnYes: Bool
    /// Whether it asks about the move alone. Claude Code says more when a yes gives more away: the folder's settings
    /// run commands, or it trusts a whole repository.
    let isPlain: Bool

    private static let title = "Moving to a new directory:"
    private static let opening = "This session hasn't worked here before."
    private static let question = squeezed(opening + """
         Is this a directory you created or one you trust? \
        Claude Code'll be able to read, edit, and execute files here. \
        Files here can run code and change settings without asking. \
        Learn more: https://code.claude.com/docs/en/permissions
        """)
    private static let no = "No, stay put"
    private static let plainYes = "Yes, move here"
    private static let yeses = [plainYes, "Yes, trust this repository", "Yes, trust it and apply them"]

    /// Nil when `rows`, a screen's non-blank rows, do not end in that question about a folder that is there. Nil too
    /// when the command came from a link: then somebody else may have written it.
    init?(rows: [String]) {
        let rows = rows.map { $0.trimmingCharacters(in: .whitespaces) }
        guard let title = rows.lastIndex(of: Self.title), let no = rows[title...].firstIndex(where: { $0.hasSuffix(Self.no) }),
              // Under the options only the line that names the keys. An input box there means the question is old text.
              rows.count == no + 3, rows[no + 2].hasPrefix("enter to confirm") else { return nil }
        switch (rows[no], rows[no + 1]) {
        case ("❯ " + Self.no, let yes) where Self.yeses.contains(yes): isOnYes = false
        case (Self.no, let yes) where Self.yeses.contains { yes == "❯ " + $0 }: isOnYes = true
        default: return nil
        }
        let body = rows[(title + 1)..<no]
        guard let end = Self.folderEnd(body) else { return nil }
        folder = body[..<end].joined()
        let words = Self.squeezed(body[end...].joined())
        guard words.contains(Self.squeezed(Self.opening)), !words.contains("fromalink") else { return nil }
        isPlain = words == Self.question && rows[no + 1].hasSuffix(Self.plainYes)
    }

    /// Where the folder's rows end: a long path takes more than one. The next must start a sentence, or it may be the
    /// rest of a path whose start happens to be another folder.
    private static func folderEnd(_ body: ArraySlice<String>) -> Int? {
        body.indices.dropFirst().last { end in
            let path = body[..<end].joined()
            var isFolder: ObjCBool = false
            return path.hasPrefix("/") && ["This ", "It's ", "It’s "].contains { body[end].hasPrefix($0) }
                && FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
        }
    }

    /// Rows break anywhere, by the terminal's width.
    private static func squeezed(_ text: String) -> String {
        text.replacing("’", with: "'").filter { !$0.isWhitespace }
    }
}
