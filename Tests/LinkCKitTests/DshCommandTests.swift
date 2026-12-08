import XCTest
@testable import LinkCKit

/// `linkc dsh [--resume <id>] [--model <id>] [--prompt <text>]`: the REPL's command line.
final class DshCommandTests: XCTestCase {
    func testNoArgumentsRunsOnTheDefaultModelInANewSession() throws {
        XCTAssertEqual(try DshCommand.parse([]), .run(DshCommand.Options(resume: nil, model: nil, prompt: nil)))
    }

    func testEveryOption() throws {
        XCTAssertEqual(
            try DshCommand.parse(["--resume", "session-1", "--model", "nvidia/x:free", "--prompt", "fix the build"]),
            .run(DshCommand.Options(resume: "session-1", model: "nvidia/x:free", prompt: "fix the build")))
    }

    func testHelp() throws {
        XCTAssertEqual(try DshCommand.parse(["--help"]), .help)
        XCTAssertEqual(try DshCommand.parse(["-h"]), .help)
        XCTAssertTrue(DshCommand.usage.contains("--resume <session id>"))
        XCTAssertTrue(DshCommand.usage.contains("--model <id>"))
        XCTAssertTrue(DshCommand.usage.contains("--prompt <text>"))
    }

    func testAnOptionWithoutAValueIsRefused() {
        for option in ["--resume", "--model", "--prompt"] {
            XCTAssertThrowsError(try DshCommand.parse([option]), option) { error in
                XCTAssertEqual(String(describing: error), "\(option) needs a value")
            }
            XCTAssertThrowsError(try DshCommand.parse([option, "  "]), option)
        }
    }

    func testAnUnknownOptionOrWordIsRefused() {
        XCTAssertThrowsError(try DshCommand.parse(["--fast"])) { error in
            XCTAssertEqual(String(describing: error), "unknown option --fast")
        }
        XCTAssertThrowsError(try DshCommand.parse(["fix", "it"])) { error in
            XCTAssertEqual(String(describing: error), "unexpected argument \"fix\": pass the first task with --prompt")
        }
    }
}
