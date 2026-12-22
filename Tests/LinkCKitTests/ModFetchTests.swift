import XCTest
@testable import LinkCKit

/// A network a test scripts: it records each request and answers as the test says, and can hold requests until
/// the test lets them go.
final class ScriptedHTTP: ModHTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var _requests: [ModHTTPRequest] = []
    private var _redirectChecks: [(URL, Bool)] = []
    private var _cancelled = 0
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var held = false
    /// What the network answers.
    var answer: @Sendable (ModHTTPRequest) throws -> ModHTTPResponse = { _ in
        ModHTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data(#"{"ok":true}"#.utf8))
    }
    /// URLs a request is redirected to: each is put to the transport's redirect check first.
    var redirects: [URL] = []

    var requests: [ModHTTPRequest] { lock.withLock { _requests } }
    var redirectChecks: [(URL, Bool)] { lock.withLock { _redirectChecks } }
    var cancelled: Int { lock.withLock { _cancelled } }
    var waitingCount: Int { lock.withLock { waiting.count } }

    /// Requests wait until `release()`.
    func hold() { lock.withLock { held = true } }

    func release() {
        let all: [CheckedContinuation<Void, Never>] = lock.withLock {
            held = false
            defer { waiting = [] }
            return waiting
        }
        for continuation in all { continuation.resume() }
    }

    func send(_ request: ModHTTPRequest, limits: ModConnectorLimits, allowRedirect: @escaping @Sendable (URL) -> Bool) async throws -> ModHTTPResponse {
        lock.withLock { _requests.append(request) }
        try await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let wait: Bool = lock.withLock {
                    if held { waiting.append(continuation) }
                    return held
                }
                if !wait { continuation.resume() }
            }
            try Task.checkCancellation()
        } onCancel: {
            lock.withLock { _cancelled += 1 }
            release()
        }
        for target in redirects {
            let allowed = allowRedirect(target)
            lock.withLock { _redirectChecks.append((target, allowed)) }
            guard allowed else { throw ModFailure(message: "refused a redirect to \(target.absoluteString)") }
        }
        return try answer(request)
    }
}

/// `$.http.fetch(url, options)`: https to the hosts `mod.json` lists, exactly, settled as a Promise on the mod's queue.
@MainActor
final class ModFetchTests: XCTestCase {
    nonisolated(unsafe) private var harness: ModHostHarness!
    nonisolated(unsafe) private var network: ScriptedHTTP!

    override func setUp() async throws {
        harness = try ModHostHarness()
        network = ScriptedHTTP()
        harness.http = network
    }

    override func tearDown() async throws {
        network.release()
        harness.cleanUp()
    }

    private func status(_ host: ModHost, _ name: String = "gh") -> ModStatus? { host.mods.first { $0.name == name } }

    private func stored(_ key: String, name: String = "gh") throws -> JSONValue? {
        try ModStore(file: ModStore.file(in: harness.storeDirectory, for: ModID(scope: .user, name: name))).get(key)
    }

    private func manifest(hosts: [String] = ["api.github.com"], permissions: [String] = ["net"]) -> String {
        let list = hosts.map { "\"\($0)\"" }.joined(separator: ", ")
        let asked = permissions.map { "\"\($0)\"" }.joined(separator: ", ")
        return #"{ "name": "gh", "version": "1.0.0", "permissions": [\#(asked)], "net": [\#(list)] }"#
    }

    /// A user mod `gh` whose `register` runs `body`.
    private func start(_ body: String, permissions: [String] = ["net"], hosts: [String] = ["api.github.com"]) async throws -> ModHost {
        try harness.writeMod("gh", manifest: manifest(hosts: hosts, permissions: permissions), index: """
        export function register($: LinkC): void {
        \(body)
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        return host
    }

    // MARK: - What may be fetched

    func testFetchNeedsItsPermission() async throws {
        try harness.writeMod("gh", index: """
        export function register($: LinkC): void {
          $.http.fetch("https://api.github.com/user")
        }
        """)
        let host = try harness.makeHost()
        await host.start(projects: [])
        XCTAssertEqual(status(host)?.lastError, #"mod gh: permission "net" not declared in mod.json (index.ts:2)"#)
        XCTAssertEqual(network.requests, [])
    }

    func testOnlyHTTPSIsFetched() async throws {
        let host = try await start(#"  $.http.fetch("http://api.github.com/user")"#)
        XCTAssertEqual(status(host)?.lastError, #"mod gh: $.http.fetch: only https is fetched, not "http://api.github.com/user" (index.ts:2)"#)
        XCTAssertEqual(network.requests, [])
    }

    func testTheHostMustBeListedExactly() async throws {
        for url in ["https://x.api.github.com/", "https://api.github.com.evil.example/", "https://github.com/", "https://127.0.0.1/"] {
            harness.cleanSurfaces()
            let host = try await start("  $.http.fetch(\(String(reflecting: url)))")
            let named = URL(string: url)!.host!
            XCTAssertEqual(status(host)?.lastError, #"mod gh: $.http.fetch: "\#(named)" is not in mod.json's "net" list (index.ts:2)"#, url)
            host.stop()
        }
        XCTAssertEqual(network.requests, [])
    }

    func testOnlyPort443IsFetched() async throws {
        let host = try await start(#"  $.http.fetch("https://api.github.com:8443/user")"#)
        XCTAssertEqual(status(host)?.lastError,
                       #"mod gh: $.http.fetch: only port 443 is fetched, not "https://api.github.com:8443/user" (index.ts:2)"#)
        XCTAssertEqual(network.requests, [])
        host.stop()
        harness.cleanSurfaces()
        let named = try await start(#"  $.http.fetch("https://api.github.com:443/user").then(() => $.store.set("done", true))"#)
        await harness.settle { (try? stored("done")) == .bool(true) }
        XCTAssertEqual(status(named)?.state, .on, status(named)?.lastError ?? "")
    }

    func testARedirectToAnotherPortIsRefused() async throws {
        network.redirects = [URL(string: "https://api.github.com:443/a")!, URL(string: "https://api.github.com:22/b")!]
        _ = try await start(#"  $.http.fetch("https://api.github.com/").catch(() => $.store.set("refused", true))"#)
        await harness.settle { (try? stored("refused")) == .bool(true) }
        XCTAssertEqual(network.redirectChecks.map(\.1), [true, false])
    }

    func testAHostIsMatchedWhateverItsCase() async throws {
        let host = try await start(#"  $.http.fetch("https://API.GitHub.com/user").then(() => $.store.set("done", true))"#)
        await harness.settle { (try? stored("done")) == .bool(true) }
        XCTAssertEqual(status(host)?.state, .on, status(host)?.lastError ?? "")
    }

    // MARK: - What comes back

    func testTheResponseSettlesThePromise() async throws {
        network.answer = { _ in ModHTTPResponse(status: 201, headers: ["x-rate": "59"], body: Data("héllo".utf8)) }
        let host = try await start("""
          $.http.fetch("https://api.github.com/repos/x/issues", {
            method: "post", headers: { Authorization: "token abc", "Content-Type": "application/json" }, body: JSON.stringify({ title: "t" }),
          }).then((r) => $.store.set("response", r))
        """)
        await harness.settle { (try? stored("response")) != nil }
        XCTAssertEqual(try stored("response"), .object([
            "status": .int(201), "headers": .object(["x-rate": .string("59")]), "text": .string("héllo"),
        ]))
        XCTAssertEqual(network.requests, [ModHTTPRequest(
            url: URL(string: "https://api.github.com/repos/x/issues")!, method: "POST",
            headers: ["Authorization": "token abc", "Content-Type": "application/json"], body: Data(#"{"title":"t"}"#.utf8))])
        XCTAssertEqual(status(host)?.state, .on)
    }

    func testAFailedRequestRejects() async throws {
        network.answer = { _ in throw ModFailure(message: "could not reach api.github.com: offline") }
        _ = try await start(#"  $.http.fetch("https://api.github.com/").catch((e: Error) => $.store.set("why", e.message))"#)
        await harness.settle { (try? stored("why")) != nil }
        XCTAssertEqual(try stored("why"), .string("$.http.fetch: could not reach api.github.com: offline"))
    }

    func testARejectionNothingCatchesTurnsTheModOff() async throws {
        network.answer = { _ in throw ModFailure(message: "could not reach api.github.com: offline") }
        let host = try await start(#"  $.http.fetch("https://api.github.com/")"#)
        await harness.settle { self.status(host)?.state == .error }
        XCTAssertEqual(status(host)?.lastError, "mod gh: uncaught (in promise): $.http.fetch: could not reach api.github.com: offline")
    }

    func testACallbackThatThrowsTurnsTheModOff() async throws {
        let host = try await start(#"  $.http.fetch("https://api.github.com/").then(() => { throw new Error("bad shape") })"#)
        await harness.settle { self.status(host)?.state == .error }
        XCTAssertEqual(status(host)?.lastError, "mod gh: uncaught (in promise): bad shape (index.ts:2)")
    }

    func testABodyThatIsNotUTF8Rejects() async throws {
        network.answer = { _ in ModHTTPResponse(status: 200, headers: [:], body: Data([0xff, 0xfe, 0x00])) }
        _ = try await start(#"  $.http.fetch("https://api.github.com/").catch((e: Error) => $.store.set("why", e.message))"#)
        await harness.settle { (try? stored("why")) != nil }
        XCTAssertEqual(try stored("why"), .string("$.http.fetch: the response from api.github.com is not UTF-8 text"))
    }

    func testARedirectIsHeldToTheListedHosts() async throws {
        network.redirects = [
            URL(string: "https://uploads.github.com/x")!, URL(string: "https://API.github.com/y")!,
            URL(string: "http://api.github.com/z")!,
        ]
        _ = try await start(
            #"  $.http.fetch("https://api.github.com/").catch((e: Error) => $.store.set("why", e.message))"#,
            hosts: ["api.github.com", "uploads.github.com"])
        await harness.settle { (try? stored("why")) != nil }
        XCTAssertEqual(network.redirectChecks.map(\.1), [true, true, false])
        XCTAssertEqual(network.redirectChecks.map(\.0.absoluteString), network.redirects.prefix(3).map(\.absoluteString))
        let elsewhere = ScriptedHTTP()
        elsewhere.redirects = [URL(string: "https://evil.example/")!]
        harness.http = elsewhere
        harness.cleanSurfaces()
        _ = try await start(#"  $.http.fetch("https://api.github.com/").catch(() => $.store.set("refused", true))"#)
        await harness.settle { (try? stored("refused")) == .bool(true) }
        XCTAssertEqual(elsewhere.redirectChecks.map(\.1), [false])
    }

    // MARK: - Arguments

    func testBadOptionsThrowAtTheCall() async throws {
        let cases: [(String, String)] = [
            (#"{ mode: "cors" }"#, #"$.http.fetch: unknown option "mode" (it takes method, headers and body)"#),
            (#"{ method: "TRACE" }"#, #"$.http.fetch: method "TRACE" is not one of DELETE, GET, HEAD, PATCH, POST, PUT"#),
            (#"{ headers: { Host: "evil.example" } }"#, #"$.http.fetch: the "Host" header is set by linkC, not by a mod"#),
            (#"{ headers: { "X-A": "a\r\nX-B: b" } }"#, #"$.http.fetch: the "X-A" header has a line break in its value"#),
            (#"{ headers: { "bad name": "x" } }"#, #"$.http.fetch: "bad name" is not a header name"#),
            (#"{ headers: { "X-N": 1 } }"#, #"$.http.fetch: the "X-N" header must be a string"#),
            (#"{ body: "x" }"#, "$.http.fetch: a GET request has no body"),
            (#"{ method: "POST", body: { a: 1 } }"#, "$.http.fetch: body must be a string (JSON.stringify an object first)"),
        ]
        for (options, message) in cases {
            harness.cleanSurfaces()
            let host = try await start(#"  try { $.http.fetch("https://api.github.com/", \#(options)) } catch (e) { $.store.set("why", (e as Error).message) }"#)
            XCTAssertEqual(try stored("why"), .string(message), options)
            host.stop()
        }
        XCTAssertEqual(network.requests, [])
    }

    func testFetchIsNotAllowedInARender() async throws {
        let host = try await start(
            #"  $.tab.add("t", "T", () => { $.http.fetch("https://api.github.com/"); return [] })"#, permissions: ["net", "tab"])
        XCTAssertEqual(status(host)?.lastError, "mod gh: a render must be pure: $.http.fetch is not allowed inside it (index.ts:2)")
        XCTAssertEqual(network.requests, [])
    }

    // MARK: - Limits

    func testAtMostFourRequestsAreInFlight() async throws {
        network.hold()
        let host = try await start("""
          for (let i = 0; i < 4; i++) $.http.fetch("https://api.github.com/" + i).then(() => $.store.set("n" + i, true))
          try { $.http.fetch("https://api.github.com/5") } catch (e) { $.store.set("fifth", (e as Error).message) }
        """)
        XCTAssertEqual(try stored("fifth"), .string("$.http.fetch: a mod may have at most 4 requests at once"))
        await harness.settle { self.network.waitingCount == 4 }
        network.release()
        await harness.settle { (try? stored("n3")) == .bool(true) }
        XCTAssertEqual(status(host)?.state, .on, status(host)?.lastError ?? "")
    }

    func testTurningTheModOffCancelsWhatIsInFlight() async throws {
        network.hold()
        let host = try await start(#"  $.http.fetch("https://api.github.com/").then(() => $.store.set("settled", true))"#)
        await harness.settle { self.network.waitingCount == 1 }
        await host.setEnabled(ModID(scope: .user, name: "gh"), false)
        await harness.settle { self.network.cancelled == 1 }
        await harness.letTasksRun(host)
        XCTAssertNil(try stored("settled"))
        XCTAssertEqual(status(host)?.state, .off)
    }
}
