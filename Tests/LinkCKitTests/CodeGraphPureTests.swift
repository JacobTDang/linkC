import XCTest
@testable import LinkCKit

/// The code graph's pure pieces: where a root's graph lives, when it is stale, and what an answer reads like.
final class CodeGraphPureTests: XCTestCase {
    // MARK: - Where a graph lives

    func testAGraphLivesInAFolderNamedByAHashOfItsRoot() {
        let graphs = URL(fileURLWithPath: "/caches/linkC/graphs", isDirectory: true)
        let location = CodeGraphLocation(root: "/Users/me/linkC", graphsDirectory: graphs)
        let folder = "/caches/linkC/graphs/759017a00bda7dfdf6a24c02109e81d4c46adf6f11c103e7e31b759800be1c58"
        XCTAssertEqual(location.directory.path, folder)
        XCTAssertEqual(location.graph.path, "\(folder)/graphify-out/graph.json")
        XCTAssertEqual(location.sidecar.path, "\(folder)/sidecar.json")
        XCTAssertEqual(location.lock.path, "\(folder)/build.lock")
    }

    func testTwoWorktreesOfOneRepositoryHaveTwoGraphs() {
        let graphs = URL(fileURLWithPath: "/caches", isDirectory: true)
        let main = CodeGraphLocation(root: "/Users/me/linkC", graphsDirectory: graphs)
        let worktree = CodeGraphLocation(root: "/Users/me/linkC/.worktrees/code-graph", graphsDirectory: graphs)
        XCTAssertNotEqual(main.directory, worktree.directory)
        XCTAssertEqual(worktree.directory.lastPathComponent, "e4e3695ac6785b5b825fbd264f43dfa22917f9bc7a2c6d65fca2b5cd6fc3abb8")
    }

    // MARK: - When a graph is stale

    private let built = CodeGraphSidecar(root: "/r", head: "aaa", fingerprint: "f1", builtAt: Date(timeIntervalSince1970: 0))

    func testAGraphBuiltFromTheSameHeadAndWorkingTreeIsFresh() {
        XCTAssertFalse(CodeGraphSidecar.needsBuild(sidecar: built, graphExists: true, head: "aaa", fingerprint: "f1"))
    }

    func testNoSidecarOrNoGraphFileNeedsABuild() {
        XCTAssertTrue(CodeGraphSidecar.needsBuild(sidecar: nil, graphExists: true, head: "aaa", fingerprint: "f1"))
        XCTAssertTrue(CodeGraphSidecar.needsBuild(sidecar: built, graphExists: false, head: "aaa", fingerprint: "f1"))
    }

    func testANewHeadOrANewWorkingTreeNeedsABuild() {
        XCTAssertTrue(CodeGraphSidecar.needsBuild(sidecar: built, graphExists: true, head: "bbb", fingerprint: "f1"))
        XCTAssertTrue(CodeGraphSidecar.needsBuild(sidecar: built, graphExists: true, head: "aaa", fingerprint: "f2"))
    }

    func testTheFingerprintFollowsTheStatusAndTheStampOfEachModifiedFile() {
        let base = CodeGraph.fingerprint(porcelain: " M a.swift", stamps: ["a.swift 10 1.0"])
        XCTAssertEqual(base, CodeGraph.fingerprint(porcelain: " M a.swift", stamps: ["a.swift 10 1.0"]))
        XCTAssertEqual(base.count, 64)
        XCTAssertNotEqual(base, CodeGraph.fingerprint(porcelain: " M a.swift\n?? b.swift", stamps: ["a.swift 10 1.0"]))
        XCTAssertNotEqual(base, CodeGraph.fingerprint(porcelain: " M a.swift", stamps: ["a.swift 11 1.0"]))
        XCTAssertNotEqual(base, CodeGraph.fingerprint(porcelain: " M a.swift", stamps: ["a.swift 10 2.0"]))
        XCTAssertNotEqual(CodeGraph.fingerprint(porcelain: "", stamps: []), base)
    }

    // MARK: - What an answer reads like

    func testTheFirstLineSaysWhatTheGraphWasBuiltFrom() {
        let built = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(
            CodeGraph.header(project: "linkC", head: "13d50ff1b2c3d4e5f60718293a4b5c6d7e8f9012", builtAt: built, now: built.addingTimeInterval(240)),
            "Graph of linkC at 13d50ff, built 4m ago; edits after that are not in it.")
        XCTAssertEqual(
            CodeGraph.header(project: "linkC", head: "13d50ff1b2c3", builtAt: built, now: built.addingTimeInterval(12)),
            "Graph of linkC at 13d50ff, built 12s ago; edits after that are not in it.")
    }

    private let header = "Graph of linkC at 13d50ff, built 4m ago; edits after that are not in it."

    func testAnAnswerIsTheHeaderThenGraphifysOutput() throws {
        let result = ProcessResult(status: 0, stdout: "Node: greet\n  Degree: 4\n\n", stderr: "")
        XCTAssertEqual(try CodeGraph.text(header: header, result: result, command: "graphify explain greet"),
                       "\(header)\nNode: greet\n  Degree: 4")
    }

    /// Exit 3 lists the candidates of an ambiguous name and 4 says nothing matched: both are answers.
    func testAnAmbiguousNameAndNoMatchAreAnswersNotErrors() throws {
        let ambiguous = ProcessResult(status: 3, stdout: "Ambiguous: 'greet' matches 2 nodes in different files.\n", stderr: "")
        XCTAssertEqual(try CodeGraph.text(header: header, result: ambiguous, command: "graphify explain greet"),
                       "\(header)\nAmbiguous: 'greet' matches 2 nodes in different files.")
        let none = ProcessResult(status: 4, stdout: "No matching nodes found.\n", stderr: "")
        XCTAssertEqual(try CodeGraph.text(header: header, result: none, command: "graphify query zzz"),
                       "\(header)\nNo matching nodes found.")
    }

    func testAnyOtherExitIsAnErrorNamingTheCommandAndTheStderr() {
        let failed = ProcessResult(status: 1, stdout: "", stderr: "error: could not load graph: bad json\n")
        XCTAssertThrowsError(try CodeGraph.text(header: header, result: failed, command: "/bin/graphify query q --graph g")) {
            XCTAssertEqual($0.localizedDescription, "`/bin/graphify query q --graph g` exited 1: error: could not load graph: bad json")
        }
        let silent = ProcessResult(status: 2, stdout: "", stderr: "")
        XCTAssertThrowsError(try CodeGraph.text(header: header, result: silent, command: "graphify query q")) {
            XCTAssertEqual($0.localizedDescription, "`graphify query q` exited 2")
        }
    }
}
