import XCTest
@testable import LinkCKit

/// Claude Code's question about moving to a new folder, which auto-accept answers from the screen.
final class DirectoryMovePromptTests: XCTestCase {
    static func rows(_ folder: [String] = ["/usr/lib"], extra: [String] = [], yes: String = "Yes, move here", onYes: Bool = false) -> [String] {
        ["  ⏺ done", "  Moving to a new directory:"] + folder.map { "  " + $0 } + [
            "  This session hasn't worked here before. Is this a directory you created or one you trust?",
            "  Claude Code'll be able to read, edit, and execute files here.",
        ] + extra + [
            "  Files here can run code and change settings without asking. Learn more: https://code.claude.com/docs/en/permissions",
            onYes ? "    No, stay put" : "  ❯ No, stay put", (onYes ? "  ❯ " : "    ") + yes,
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

    /// Claude Code adds lines when a yes gives more away: a repo's settings, its hooks, its other worktrees.
    func testAQuestionThatSaysMoreIsNotPlain() throws {
        XCTAssertEqual(DirectoryMovePrompt(rows: Self.rows())?.isPlain, true)
        for more in ["This directory configures hooks that run commands, declared in", "This directory pre-approves Bash(*)",
                     "It’s in a worktree of:", "This directory is new."] {
            for rows in [Self.rows(extra: [more]), Self.rows(["/usr/lib", more]), Self.rows(["/usr/l", "ib", more, "/usr"])] {
                let asked = try XCTUnwrap(DirectoryMovePrompt(rows: rows), more)
                XCTAssertFalse(asked.isPlain, more)
                XCTAssertEqual(asked.folder, "/usr/lib", more)
            }
        }
        for yes in ["Yes, trust this repository", "Yes, trust it and apply them"] {
            XCTAssertEqual(DirectoryMovePrompt(rows: Self.rows(yes: yes))?.isPlain, false, yes)
            XCTAssertEqual(DirectoryMovePrompt(rows: Self.rows(yes: yes, onYes: true))?.isOnYes, true, yes)
        }
    }

    func testAQuestionThatIsNotUnderstoodIsTheUsers() {
        for link in [["This command came from a link."], ["This command may have come from a", "link."]] {
            XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(["/usr/lib"] + link)))
            XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(extra: link)))
        }
        XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(["/no/such/folder"])))
        XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(["/usr", "-gone", "This directory is new."])), "not the folder its first row names")
        XCTAssertNil(DirectoryMovePrompt(rows: Self.rows(yes: "Yes, and something new")))
    }

    func testTheSameWordsInTheConversationAreNoQuestion() {
        XCTAssertNil(DirectoryMovePrompt(rows: Self.rows() + ["────────", "❯ "]))
        XCTAssertNil(DirectoryMovePrompt(rows: ["Moving to a new directory:"]))
        XCTAssertNil(DirectoryMovePrompt(rows: []))
    }
}
