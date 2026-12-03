import XCTest
@testable import LinkCKit

final class CodeGraphRequestTests: XCTestCase {
    private let graph = "/caches/graphs/abc/graphify-out/graph.json"

    // MARK: - Parsing

    func testQueryIsTheDefaultMode() throws {
        XCTAssertEqual(try CodeGraphRequest.parse(["question": "where is login handled"]),
                       .query(question: "where is login handled", budget: nil))
    }

    func testEachModeTakesItsOwnArguments() throws {
        XCTAssertEqual(try CodeGraphRequest.parse(["mode": "query", "question": "q", "budget": 500]),
                       .query(question: "q", budget: 500))
        XCTAssertEqual(try CodeGraphRequest.parse(["mode": "path", "from": "A", "to": "B"]), .path(from: "A", to: "B"))
        XCTAssertEqual(try CodeGraphRequest.parse(["mode": "explain", "node": "X"]), .explain(node: "X"))
        XCTAssertEqual(try CodeGraphRequest.parse(["mode": "affected", "node": "X"]), .affected(node: "X"))
    }

    func testValuesAreTrimmed() throws {
        XCTAssertEqual(try CodeGraphRequest.parse(["mode": "path", "from": "  A\n", "to": " B "]), .path(from: "A", to: "B"))
    }

    func testAnArgumentTheModeDoesNotUseIsIgnored() throws {
        XCTAssertEqual(try CodeGraphRequest.parse(["mode": "explain", "node": "X", "question": "q", "budget": 9]),
                       .explain(node: "X"))
    }

    private func refusal(_ arguments: [String: Any], line: UInt = #line) -> String {
        do {
            _ = try CodeGraphRequest.parse(arguments)
            XCTFail("expected a refusal for \(arguments)", line: line)
            return ""
        } catch {
            return error.localizedDescription
        }
    }

    func testAnUnknownModeIsRefusedWithTheModes() {
        XCTAssertEqual(refusal(["mode": "find", "question": "q"]),
                       #"mode must be query, path, explain or affected, not "find""#)
        XCTAssertEqual(refusal(["mode": 3, "question": "q"]), "mode must be query, path, explain or affected")
    }

    func testAMissingArgumentIsRefusedByName() {
        XCTAssertEqual(refusal([:]), "question is required for mode query")
        XCTAssertEqual(refusal(["question": "   "]), "question is required for mode query")
        XCTAssertEqual(refusal(["mode": "path", "from": "A"]), "from and to are required for mode path")
        XCTAssertEqual(refusal(["mode": "path", "to": "B"]), "from and to are required for mode path")
        XCTAssertEqual(refusal(["mode": "explain"]), "node is required for mode explain")
        XCTAssertEqual(refusal(["mode": "affected", "node": ""]), "node is required for mode affected")
    }

    func testABudgetThatIsNotAPositiveWholeNumberIsRefused() {
        let budgets: [Any] = [0, -5, 8001, 100_000, 2.5, "10"]
        for budget in budgets {
            XCTAssertEqual(refusal(["question": "q", "budget": budget]), "budget must be a whole number of tokens from 1 to 8000", "\(budget)")
        }
    }

    func testTheBudgetRangeIsOneToEightThousand() throws {
        XCTAssertEqual(try CodeGraphRequest.parse(["question": "q", "budget": 1]), .query(question: "q", budget: 1))
        XCTAssertEqual(try CodeGraphRequest.parse(["question": "q", "budget": 8000]), .query(question: "q", budget: 8000))
    }

    /// Graphify reads an argument that starts with a dash as an option: `--graph` would point it at another file.
    func testAValueThatStartsWithADashIsRefused() {
        XCTAssertEqual(refusal(["question": "--graph /etc/hosts"]), #"question must not start with "-""#)
        XCTAssertEqual(refusal(["mode": "path", "from": "A", "to": "-x"]), #"to must not start with "-""#)
        XCTAssertEqual(refusal(["mode": "explain", "node": "-x"]), #"node must not start with "-""#)
    }

    // MARK: - Graphify's command line

    func testQueryArguments() {
        XCTAssertEqual(CodeGraphRequest.query(question: "where is x", budget: nil).graphifyArguments(graph: graph),
                       ["query", "where is x", "--graph", graph])
        XCTAssertEqual(CodeGraphRequest.query(question: "where is x", budget: 500).graphifyArguments(graph: graph),
                       ["query", "where is x", "--graph", graph, "--budget", "500"])
    }

    func testPathExplainAndAffectedArguments() {
        XCTAssertEqual(CodeGraphRequest.path(from: "A", to: "B").graphifyArguments(graph: graph), ["path", "A", "B", "--graph", graph])
        XCTAssertEqual(CodeGraphRequest.explain(node: "X").graphifyArguments(graph: graph), ["explain", "X", "--graph", graph])
        XCTAssertEqual(CodeGraphRequest.affected(node: "X").graphifyArguments(graph: graph), ["affected", "X", "--graph", graph])
    }
}
