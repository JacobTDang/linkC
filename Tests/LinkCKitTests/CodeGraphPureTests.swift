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
        XCTAssertEqual(location.buildRecord.path, "\(folder)/build.json")
        XCTAssertEqual(location.output.path, "\(folder)/graphify-out")
        XCTAssertEqual(location.staging(id: "7F3").path, "\(folder)/build-7F3")
    }

    func testABuildWritesIntoItsOwnFolderAndNeverTheGraphInUse() {
        let folder = URL(fileURLWithPath: "/caches/graphs/abc", isDirectory: true)
        let staging = folder.appendingPathComponent("build-7F3", isDirectory: true)
        let build = CodeGraphBuild(graphify: "/bin/graphify", root: "/r", staging: staging, seed: nil)
        XCTAssertEqual(build.arguments, ["extract", "/r", "--code-only", "--out", staging.path])
        XCTAssertEqual(CodeGraphBuild.environment, ["GRAPHIFY_BACKEND": "none"])
        XCTAssertEqual(build.graph.path, "\(staging.path)/graphify-out/graph.json")
        XCTAssertEqual(build.stdoutFile.path, "\(staging.path)/stdout.log")
        XCTAssertEqual(build.stderrFile.path, "\(staging.path)/stderr.log")
        XCTAssertEqual(build.exitFile.path, "\(staging.path)/exit")
        XCTAssertEqual(build.command, "GRAPHIFY_BACKEND=none /bin/graphify extract /r --code-only --out \(staging.path)")
    }

    func testTwoWorktreesOfOneRepositoryHaveTwoGraphs() {
        let graphs = URL(fileURLWithPath: "/caches", isDirectory: true)
        let main = CodeGraphLocation(root: "/Users/me/linkC", graphsDirectory: graphs)
        let worktree = CodeGraphLocation(root: "/Users/me/linkC/.worktrees/code-graph", graphsDirectory: graphs)
        XCTAssertNotEqual(main.directory, worktree.directory)
        XCTAssertEqual(worktree.directory.lastPathComponent, "e4e3695ac6785b5b825fbd264f43dfa22917f9bc7a2c6d65fca2b5cd6fc3abb8")
    }

    // MARK: - When a graph is stale

    private let built = CodeGraphSidecar(root: "/r", head: "aaa", fingerprint: "f1", builtAt: Date(timeIntervalSince1970: 0), graphifyVersion: "graphify 0.9.125")

    private func standing(_ sidecar: CodeGraphSidecar?, graphExists: Bool = true, head: String = "aaa", fingerprint: String = "f1",
                          version: String = "graphify 0.9.125") -> CodeGraphSidecar.Standing {
        CodeGraphSidecar.standing(of: sidecar, graphExists: graphExists, head: head, fingerprint: fingerprint, graphifyVersion: version)
    }

    func testAGraphBuiltFromTheSameHeadAndWorkingTreeIsFresh() {
        XCTAssertEqual(standing(built), .fresh)
    }

    func testNoSidecarOrNoGraphFileLeavesNothingToAnswerFrom() {
        XCTAssertEqual(standing(nil), .unusable)
        XCTAssertEqual(standing(built, graphExists: false), .unusable)
    }

    func testANewHeadOrANewWorkingTreeLeavesTheGraphStaleButUsable() {
        XCTAssertEqual(standing(built, head: "bbb"), .stale)
        XCTAssertEqual(standing(built, fingerprint: "f2"), .stale)
    }

    /// A graph from another Graphify may not load, or may mean something else: it is rebuilt, not answered from.
    func testAGraphFromAnotherGraphifyVersionIsNotUsed() {
        XCTAssertEqual(standing(built, version: "graphify 0.9.126"), .unusable)
    }

    func testTheFingerprintFollowsTheStampOfEachIndexedFileAndIsEmptyWithNone() {
        let base = CodeGraph.fingerprint(stamps: ["a.swift 10 1.0"])
        XCTAssertEqual(base, CodeGraph.fingerprint(stamps: ["a.swift 10 1.0"]))
        XCTAssertEqual(base.count, 64)
        XCTAssertNotEqual(base, CodeGraph.fingerprint(stamps: ["a.swift 11 1.0"]))
        XCTAssertNotEqual(base, CodeGraph.fingerprint(stamps: ["a.swift 10 2.0"]))
        XCTAssertNotEqual(base, CodeGraph.fingerprint(stamps: ["a.swift 10 1.0", "b.swift 1 1.0"]))
        XCTAssertEqual(CodeGraph.fingerprint(stamps: []), "", "a clean tree has no fingerprint")
    }

    // MARK: - Which files the working tree's fingerprint covers

    func testOnlyFilesGraphifyIndexesAreCovered() {
        for path in ["a.swift", "Sources/LinkCKit/Core/Domain.swift", "src/app.ts", "main.py", "Main.java", "lib/x.RB", "deep/er/file.go"] {
            XCTAssertTrue(CodeGraphWorkingTree.isIndexed(path), path)
        }
        for path in ["README.md", "notes.txt", "logo.png", "Makefile", "docs/spec.pdf", "package-lock.json", "web/yarn.lock", "x/pnpm-lock.yaml", "Cargo.lock",
                     "node_modules/pkg/index.js", "web/dist/bundle.js", "build/Generated.swift", "pkg/__pycache__/x.py", "target/debug/x.rs"] {
            XCTAssertFalse(CodeGraphWorkingTree.isIndexed(path), path)
        }
    }

    /// Graphify reads these by name, whatever their extension: `PACKAGE_MANIFEST_NAMES` in `manifest_ingest.py`.
    func testPackageManifestsAreCoveredByName() {
        for path in ["pyproject.toml", "svc/Cargo.toml", "go.mod", "java/pom.xml", "apm.yml", "Package.swift", "web/package.json", "CARGO.TOML"] {
            XCTAssertTrue(CodeGraphWorkingTree.isIndexed(path), path)
        }
        for path in ["rustfmt.toml", "go.sum", "settings.xml", "mod.go.txt"] {
            XCTAssertFalse(CodeGraphWorkingTree.isIndexed(path), path)
        }
    }

    /// Folders that hold no project code: git's own, build output, and the state tools keep (`.omc`, `.superpowers`),
    /// besides the ones Graphify skips itself.
    func testFoldersThatHoldNoProjectCodeAreNotCovered() {
        for path in [".omc/state.json", ".superpowers/plan.swift", ".build/debug/x.swift", ".git/hooks/pre-commit.sh", "Sources/.cache/x.swift",
                     ".claude/worktrees/task/a.swift", ".worktrees/code-graph/a.swift", ".venv/lib/x.py", ".idea/plugin.py", "pkg/.omc/a.json"] {
            XCTAssertFalse(CodeGraphWorkingTree.isIndexed(path), path)
        }
    }

    /// Graphify indexes the other dot-folders, a project's workflows and tool settings among them.
    func testDotFoldersGraphifyReadsAreCovered() {
        for path in [".github/workflows/ci.yml", ".claude/hooks/run.py", ".claude/settings.json", ".circleci/config.yml", "Sources/.hidden/x.swift"] {
            XCTAssertTrue(CodeGraphWorkingTree.isIndexed(path), path)
        }
    }

    /// Graphify reads an extensionless file as a script when it starts with `#!`; a file of fewer than two bytes cannot.
    func testAnExtensionlessFileIsAScriptWhenItStartsWithAShebang() throws {
        let top = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-shebang-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: top, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: top) }
        for (name, text) in [("empty", ""), ("one", "#"), ("two", "#!"), ("text", "hello there"), ("env", "#!/usr/bin/env python3\n")] {
            try text.write(to: top.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let stamps = try CodeGraphWorkingTree.stamps(ofModified: ["empty", "one", "two", "text", "env"], in: top)
        XCTAssertEqual(stamps.map { $0.split(separator: " ")[0] }, ["two", "env"])
    }

    // MARK: - What an answer reads like

    func testTheFirstLineSaysWhatTheGraphWasBuiltFrom() {
        let built = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(
            CodeGraph.header(project: "linkC", head: "13d50ff1b2c3d4e5f60718293a4b5c6d7e8f9012", uncommitted: false,
                             builtAt: built, now: built.addingTimeInterval(240)),
            "Graph of linkC at 13d50ff, built 4m ago; edits since then are not in it.")
    }

    /// A graph built over a dirty working tree holds the changes that were in it; the first line says so.
    func testTheFirstLineSaysWhenTheGraphIncludesUncommittedChanges() {
        let built = Date(timeIntervalSince1970: 1_000)
        XCTAssertEqual(
            CodeGraph.header(project: "linkC", head: "13d50ff1b2c3", uncommitted: true, builtAt: built, now: built.addingTimeInterval(12)),
            "Graph of linkC at 13d50ff plus uncommitted changes, built 12s ago; edits since then are not in it.")
    }

    private let header = "Graph of linkC at 13d50ff, built 4m ago; edits since then are not in it."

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

    func testAFailureWithNothingOnStderrReportsTheTailOfStdout() {
        let failed = ProcessResult(status: 1, stdout: "Traceback (most recent call last):\nValueError: boom\n", stderr: "")
        XCTAssertThrowsError(try CodeGraph.text(header: header, result: failed, command: "graphify query q")) {
            XCTAssertEqual($0.localizedDescription, "`graphify query q` exited 1: Traceback (most recent call last): ValueError: boom")
        }
    }

    // MARK: - How much an answer may say

    private func truncation(_ lines: Int) -> String {
        "… truncated: \(lines) more \(lines == 1 ? "line" : "lines"). Narrow it (a more specific name or path::symbol, or a lower budget)."
    }

    func testAnAnswerWithinTheLimitIsReturnedWhole() throws {
        let lines = (1...1200).map { String(format: "line %04d", $0) }   // 11,999 characters
        let result = ProcessResult(status: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "")
        XCTAssertEqual(try CodeGraph.text(header: header, result: result, command: "graphify query q"),
                       "\(header)\n" + lines.joined(separator: "\n"))
    }

    func testALongAnswerIsCutAtALineBoundaryAndSaysHowMuchWasLeftOut() throws {
        let lines = (1...2000).map { String(format: "line %04d", $0) }   // 19,999 characters
        let result = ProcessResult(status: 0, stdout: lines.joined(separator: "\n") + "\n", stderr: "")
        let text = try CodeGraph.text(header: header, result: result, command: "graphify affected X")
        XCTAssertEqual(CodeGraph.outputLimit, 12_000)
        XCTAssertEqual(text, "\(header)\n" + lines.prefix(1200).joined(separator: "\n") + "\n" + truncation(800))
    }

    func testOneLineLeftOutIsCountedInTheSingular() throws {
        let lines = (1...1201).map { String(format: "line %04d", $0) }
        let result = ProcessResult(status: 0, stdout: lines.joined(separator: "\n"), stderr: "")
        let text = try CodeGraph.text(header: header, result: result, command: "graphify query q")
        XCTAssertTrue(text.hasSuffix("\n" + truncation(1)), text)
    }

    func testOneLineLongerThanTheLimitIsCutAndTheRestCounted() throws {
        let result = ProcessResult(status: 3, stdout: String(repeating: "x", count: 15_000) + "\nsecond\nthird\n", stderr: "")
        let text = try CodeGraph.text(header: header, result: result, command: "graphify explain X")
        XCTAssertEqual(text, "\(header)\n" + String(repeating: "x", count: 12_000) + "\n" + truncation(2))
    }
}
