import XCTest
@testable import LinkCKit

/// Claude Code's question about moving to a new folder, which auto-accept answers from the screen.
final class DirectoryMovePromptTests: XCTestCase {
    static func rows(_ folder: [String] = ["/usr/lib"], extra: [String] = [], onYes: Bool = false) -> [String] {
        ["  ⏺ done", "  Moving to a new directory:"] + folder.map { "  " + $0 } + [
            "  This session hasn't worked here before. Is this a directory you created or one you trust?",
            "  Claude Code'll be able to read, edit, and execute files here.",
        ] + extra + [
            "  Files here can run code and change settings without asking. Learn more: https://code.claude.com/docs/en/permissions",
            onYes ? "    No, stay put" : "  ❯ No, stay put", onYes ? "  ❯ Yes, move here" : "    Yes, move here",
            "  enter to confirm · esc to cancel",
        ]
    }

    func testThePlainQuestionIsRead() throws {
        let asked = try XCTUnwrap(DirectoryMovePrompt(rows: Self.rows()))
        XCTAssertEqual(asked.folder, "/usr/lib")
        XCTAssertFalse(asked.isOnYes)
        XCTAssertEqual(DirectoryMovePrompt(rows: Self.rows(onYes: true))?.isOnYes, true)
        XCTAssertEqual(DirectoryMovePrompt(rows: Self.rows(["/usr/l", "ib"]))?.folder, "/usr/lib", "a narrow terminal breaks the path")
    }

    /// Claude Code adds these when a yes gives more away: they are the user's to read.
    func testAQuestionThatSaysMoreIsTheUsers() {
        for more in ["This directory configures hooks that run commands, declared in", "This command came from a link.",
                     "This directory pre-approves Bash(*)", "Trusting it trusts that whole repository"] {
            XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(extra: [more])), more)
            XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(["/usr/lib", more])), more)
        }
        XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(["/no/such/folder"])))
    }

    func testTheSameWordsInTheConversationAreNoQuestion() {
        XCTAssertNil(DirectoryMovePrompt(rows: Self.rows() + ["────────", "❯ "]))
        XCTAssertNil(DirectoryMovePrompt(rows: ["Moving to a new directory:"]))
        XCTAssertNil(DirectoryMovePrompt(rows: []))
    }
}
