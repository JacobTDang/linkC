import XCTest
@testable import LinkCKit

/// Promises in a mod: their callbacks run inside the call that settled them, under its time limit, and a
/// rejection nothing catches turns the mod off the way an uncaught throw does.
@MainActor
final class ModPromiseTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!

    override func setUp() async throws {
        harness = try ModHostHarness()
    }

    override func tearDown() async throws {
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String) -> ModStatus? { host.mods.first { $0.name == name } }

    private func stored(_ name: String, _ key: String) throws -> JSONValue? {
        try ModStore(file: ModStore.file(in: harness.storeDirectory, for: ModID(scope: .user, name: name))).get(key)
    }

    func testAnUncaughtRejectionTurnsTheModOff() async throws {
        try harness.writeMod("p", index: """
        export function register($: LinkC): void {
          Promise.reject(new Error("boom"))
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "p")?.state, .error)
        XCTAssertEqual(status(host, "p")?.lastError, "mod p: uncaught (in promise): boom (index.ts:2)")
        XCTAssertEqual(harness.toasts.last?.tone, .error)
    }

    func testACaughtRejectionIsTheModsOwnBusiness() async throws {
        try harness.writeMod("p", index: """
        export function register($: LinkC): void {
          Promise.reject(new Error("boom")).catch((e: Error) => $.store.set("caught", e.message))
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host, "p")?.state, .on, status(host, "p")?.lastError ?? "")
        XCTAssertEqual(try stored("p", "caught"), .string("boom"))
    }

    func testAThenCallbackRunsUnderTheTimeLimit() async throws {
        try harness.writeMod("p", index: """
        export function register($: LinkC): void {
          Promise.resolve().then(() => { for (;;) {} })
        }
        """)
        let host = try harness.makeHost(timeLimit: 0.1)
        await host.start(projects: [])
        XCTAssertEqual(status(host, "p")?.state, .error)
        XCTAssertTrue(status(host, "p")?.lastError?.contains("ran longer than 100 ms") == true, status(host, "p")?.lastError ?? "")
    }

    func testAnAsyncCommandThatThrowsLateTurnsTheModOff() async throws {
        try harness.writeMod("p", permissions: ["commands"], index: """
        export function register($: LinkC): void {
          $.command.add({ id: "go", title: "Go", run: async () => { await null; throw new Error("late") } })
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        let command = try XCTUnwrap(host.commands(for: nil).first)
        host.run(command)
        await host.idle()
        XCTAssertEqual(status(host, "p")?.state, .error)
        XCTAssertEqual(status(host, "p")?.lastError, "mod p: uncaught (in promise): late (index.ts:2)")
    }
}
