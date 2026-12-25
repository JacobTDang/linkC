import XCTest
@testable import LinkCKit

/// What one session takes of the Mac, told apart from the others by the process it runs in.
final class SessionLoadTests: XCTestCase {
    private let gb: UInt64 = 1 << 30

    private func program(_ name: String, under parent: pid_t, _ cores: Double, _ memory: UInt64) -> SystemFigures.Program {
        SystemFigures.Program(name: name, parent: parent, cores: cores, memory: memory)
    }

    func testASessionCountsEverythingUnderItAndNothingElse() throws {
        let loads = SessionLoad.all(roots: ["one": 10, "two": 20, "gone": 99], in: [
            1: program("linkC", under: 0, 3, 5 * gb),
            10: program("claude", under: 1, 0.1, gb),
            11: program("zsh", under: 10, 0, 0), 12: program("swift-build", under: 11, 2, gb / 2), 13: program("swift-build", under: 11, 1.5, gb / 2),
            20: program("claude", under: 1, 0.2, gb / 5),
        ])
        XCTAssertEqual(Set(loads.keys), ["one", "two"])
        let one = try XCTUnwrap(loads["one"])
        XCTAssertEqual(one.words, "swift-build  3.6 cores 2.0 GB", "a program at work is named")
        XCTAssertEqual(one.help, """
            This session and everything it started: 3.6 cores, 2.0 GB
            itself: 0.1 cores, 1.0 GB
            swift-build ×2: 3.5 cores, 1.0 GB
            zsh: 0.0 cores, 0 MB
            """)
        XCTAssertEqual(loads["two"]?.words, "0.2 cores 205 MB")
    }

    func testALongListIsCut() throws {
        let below = (0..<11).map { program("tool\($0)", under: 1, 0, gb) }
        let lines = SessionLoad(own: program("claude", under: 0, 0, 0), below: below).help.split(separator: "\n")
        XCTAssertEqual(lines.count, 11)
        XCTAssertEqual(lines.last, "and 3 more")
    }

    func testAnInterpreterGoesByWhatItRuns() {
        let cases: [(String, [String], String)] = [
            ("swift-build", ["swift-build"], "swift-build"),
            ("node", ["node", "--max-old-space-size=4", "/x/node_modules/shop-mcp/dist/index.js"], "shop-mcp"),
            ("python3.12", ["python3", "-m", "shop.server", "--worker"], "shop"),
            ("python3.12", ["python3", "/x/train.py"], "train"),
            ("Python", ["Python", "-c", "print(1)"], "Python"),
            ("node", ["node"], "node"), ("node", [], "node"),
        ]
        for (command, arguments, name) in cases { XCTAssertEqual(ProgramName.of(command, arguments: arguments), name) }
    }

    func testTheBarsHelpListsTheSessionsHeaviestFirst() throws {
        let loads = [("small", gb), ("big", 3 * gb)].map { title, memory in
            (title: title, load: SessionLoad(own: program("claude", under: 0, 0.5, memory), below: []))
        }
        let content = SystemBarContent(figures: nil, api: .checking, coreCount: 8, memoryTotal: 8 * gb, sessions: loads)
        let help = try XCTUnwrap(content.fitting(columns: 500).trailing).help
        XCTAssertTrue(help.hasSuffix("\nbig: 0.5 cores, 3.0 GB\nsmall: 0.5 cores, 1.0 GB"), help)
    }
}
