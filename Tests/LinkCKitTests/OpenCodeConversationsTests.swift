import XCTest
@testable import LinkCKit

/// How linkC opens an OpenCode conversation and reads OpenCode's own answers about it. The JSON
/// below is the shape OpenCode printed for `session export --sanitize` (2.2.5) and
/// `session list --format json` (2.4.1).
final class OpenCodeConversationsTests: XCTestCase {
    /// OpenCode's free tier refuses a conversation created through `--session <id>` (2.4.1), so a new
    /// conversation is launched with no flag at all and OpenCode names it.
    func testANewConversationIsLaunchedWithNoSessionFlag() {
        XCTAssertEqual(OpenCodeConversations.launchArguments(conversationId: nil), [])
    }

    /// `--session` reopens a conversation OpenCode already saved, which the free tier allows.
    func testAReopenedConversationIsNamedWithTheSessionFlag() {
        XCTAssertEqual(OpenCodeConversations.launchArguments(conversationId: "ses_db055f6dcffegzQcBHah4xkRAs"),
                       ["--session", "ses_db055f6dcffegzQcBHah4xkRAs"])
    }

    func testTheModelIsReadFromTheExportsInfo() throws {
        let export = #"{"info":{"id":"ses_linkcabc","agent":"build","model":{"id":"big-pickle","providerID":"opencode","variant":"default"}},"messages":[{"model":{"id":"deepseek-v4.1-flash-free","providerID":"opencode"}}]}"#
        XCTAssertEqual(try OpenCodeConversations.model(fromExport: export), "opencode/big-pickle")
    }

    func testAnExportWithNoModelIsAnError() {
        XCTAssertThrowsError(try OpenCodeConversations.model(fromExport: #"{"info":{"id":"ses_x"},"messages":[]}"#))
        XCTAssertThrowsError(try OpenCodeConversations.model(fromExport: #"{"info":{"model":{"id":"","providerID":"opencode"}}}"#))
        XCTAssertThrowsError(try OpenCodeConversations.model(fromExport: "Session not found"))
    }

    /// `session list` covers the whole project (every worktree of the repo); only the folder's own count.
    /// `created` and `updated` are milliseconds since 1970.
    func testTheListKeepsOnlyTheFoldersConversationsNewestFirst() throws {
        let list = """
        [
          {"id": "ses_c", "updated": 3000, "created": 2500, "directory": "/repo"},
          {"id": "ses_b", "updated": 2000, "created": 1500, "directory": "/repo/.worktrees/other"},
          {"id": "ses_a", "updated": 1000, "created": 500, "directory": "/repo/"}
        ]
        """
        XCTAssertEqual(try OpenCodeConversations.conversations(fromList: list, in: "/repo"), [
            OpenCodeConversation(id: "ses_c", created: Date(timeIntervalSince1970: 2.5)),
            OpenCodeConversation(id: "ses_a", created: Date(timeIntervalSince1970: 0.5))
        ])
        XCTAssertEqual(try OpenCodeConversations.conversations(fromList: "[]", in: "/repo"), [])
    }

    func testAListThatIsNotJSONIsAnError() {
        XCTAssertThrowsError(try OpenCodeConversations.conversations(fromList: "Error: something", in: "/repo"))
    }

    /// linkC tells a new conversation by when OpenCode made it; a list that cannot say is an error, not a guess.
    func testAConversationWithNoCreatedTimeIsAnError() {
        XCTAssertThrowsError(try OpenCodeConversations.conversations(
            fromList: #"[{"id": "ses_a", "updated": 1000, "directory": "/repo"}]"#, in: "/repo")) { error in
            XCTAssertTrue(String(describing: error).contains("ses_a"), String(describing: error))
        }
    }

    /// Only a missing conversation is an answer; any other failure is reported, with OpenCode's reason.
    func testOnlySessionNotFoundMeansTheConversationIsMissing() {
        XCTAssertTrue(OpenCodeConversations.isMissing(ProcessResult(status: 1, stdout: "", stderr: "Session not found: ses_linkcnope")))
        XCTAssertFalse(OpenCodeConversations.isMissing(ProcessResult(status: 1, stdout: "", stderr: "database is locked")))
        XCTAssertFalse(OpenCodeConversations.isMissing(ProcessResult(status: 0, stdout: "{}", stderr: "")))
    }
}
