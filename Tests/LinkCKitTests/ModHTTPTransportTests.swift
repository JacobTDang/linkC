import XCTest
@testable import LinkCKit

/// A server a `URLProtocol` plays, by path: what the live transport meets on the wire, without the network.
final class StubServer: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _seen: [URLRequest] = []
    static var seen: [URLRequest] { lock.withLock { _seen } }
    static func reset() { lock.withLock { _seen = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    private func respond(_ status: Int, _ headers: [String: String] = [:], url: URL? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: url ?? request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    override func startLoading() {
        Self.lock.withLock { Self._seen.append(request) }
        let client = client!
        switch request.url!.path {
        case "/ok":
            client.urlProtocol(self, didReceive: respond(200, ["Content-Type": "text/plain", "Set-Cookie": "s=1", "X-Rate": "59"]),
                               cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data("hello".utf8))
            client.urlProtocolDidFinishLoading(self)
        case "/declared-big":
            client.urlProtocol(self, didReceive: respond(200, ["Content-Length": "100"]), cacheStoragePolicy: .notAllowed)
            client.urlProtocol(self, didLoad: Data(repeating: 65, count: 100))
            client.urlProtocolDidFinishLoading(self)
        case "/streamed-big":
            client.urlProtocol(self, didReceive: respond(200), cacheStoragePolicy: .notAllowed)
            for _ in 0..<10 { client.urlProtocol(self, didLoad: Data(repeating: 65, count: 8)) }
            client.urlProtocolDidFinishLoading(self)
        case "/redirect-in":
            let target = URL(string: "https://api.github.com/ok")!
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: respond(302, ["Location": target.absoluteString]))
        case "/redirect-out":
            let target = URL(string: "https://evil.example/ok")!
            client.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: respond(302, ["Location": target.absoluteString]))
        case "/hang":
            break
        default:
            client.urlProtocol(self, didReceive: respond(404), cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

/// The live `$.http.fetch` transport: the body limit as it arrives, redirects held to the hosts, the time limit,
/// cancellation, and nothing of the system's sent along.
final class ModHTTPTransportTests: XCTestCase {
    private var limits: ModConnectorLimits {
        var limits = ModConnectorLimits()
        limits.fetchBodyLimit = 50
        limits.fetchTimeout = 0.5
        return limits
    }

    private let transport = URLSessionModTransport(baseConfiguration: {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubServer.self]
        return configuration
    })

    private let github: @Sendable (URL) -> Bool = { $0.scheme == "https" && $0.host == "api.github.com" }

    override func setUp() { StubServer.reset() }

    private func get(_ path: String, headers: [String: String] = [:]) -> ModHTTPRequest {
        ModHTTPRequest(url: URL(string: "https://api.github.com\(path)")!, method: "GET", headers: headers, body: nil)
    }

    private func failure(_ path: String, file: StaticString = #filePath, line: UInt = #line) async -> String? {
        do {
            let response = try await transport.send(get(path), limits: limits, allowRedirect: github)
            XCTFail("expected a failure, got \(response.status)", file: file, line: line)
            return nil
        } catch let failure as ModFailure {
            return failure.message
        } catch {
            XCTFail("expected a ModFailure, got \(error)", file: file, line: line)
            return nil
        }
    }

    func testAnAnswerComesBackWithLowercaseHeaders() async throws {
        let response = try await transport.send(get("/ok", headers: ["Authorization": "token abc"]), limits: limits, allowRedirect: github)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(response.body, Data("hello".utf8))
        XCTAssertEqual(response.headers["x-rate"], "59")
        XCTAssertEqual(StubServer.seen.first?.value(forHTTPHeaderField: "Authorization"), "token abc")
    }

    func testNoCookieIsKeptOrSent() async throws {
        _ = try await transport.send(get("/ok"), limits: limits, allowRedirect: github)
        _ = try await transport.send(get("/ok"), limits: limits, allowRedirect: github)
        XCTAssertEqual(StubServer.seen.count, 2)
        XCTAssertNil(StubServer.seen[1].value(forHTTPHeaderField: "Cookie"))
    }

    func testABodyOverTheLimitFailsWhenItSaysSo() async {
        let message = await failure("/declared-big")
        XCTAssertEqual(message, "the response from api.github.com is over the 0 MB limit")
    }

    func testABodyOverTheLimitFailsAsItArrives() async {
        let message = await failure("/streamed-big")
        XCTAssertEqual(message, "the response from api.github.com is over the 0 MB limit")
    }

    func testARedirectToAListedHostIsFollowed() async throws {
        let response = try await transport.send(get("/redirect-in"), limits: limits, allowRedirect: github)
        XCTAssertEqual(response.status, 200)
        XCTAssertEqual(StubServer.seen.map(\.url?.path), ["/redirect-in", "/ok"])
    }

    func testARedirectElsewhereFails() async {
        let message = await failure("/redirect-out")
        XCTAssertEqual(message, #"api.github.com redirected to evil.example, which is not an https host in mod.json's "net" list"#)
        XCTAssertEqual(StubServer.seen.map(\.url?.host), ["api.github.com"])
    }

    func testAServerThatNeverAnswersRunsOutOfTime() async {
        let message = await failure("/hang")
        XCTAssertEqual(message, "api.github.com did not finish within 0.5 s")
    }

    func testCancellingStopsTheRequest() async {
        let (transport, request, limits, github) = (transport, get("/hang"), limits, github)
        let task = Task { try await transport.send(request, limits: limits, allowRedirect: github) }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual((error as? ModFailure)?.message, "cancelled: the mod stopped")
        }
    }
}
