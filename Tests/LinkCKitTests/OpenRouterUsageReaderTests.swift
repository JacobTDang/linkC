import XCTest
@testable import LinkCKit

/// dsh's usage: how many of OpenRouter's free-model requests the key has used today. The key is read from
/// dsh's own `.env` and goes only to OpenRouter; no test touches the network or a real key.
final class OpenRouterUsageReaderTests: XCTestCase {
    private let key = "test-key-9f3a1c"
    private let now = Date(timeIntervalSince1970: 1_797_000_000)   // 2026-12-11T14:00:00Z
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("openrouter-usage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    // MARK: - The .env file

    func testItFindsThePlainAssignment() throws {
        XCTAssertEqual(try DotEnv.value(for: "OPENROUTER_API_KEY", in: "OPENROUTER_API_KEY=abc123\n"), "abc123")
    }

    func testItTakesTheKeyAmongOtherLines() throws {
        let text = """
            # dsh's settings
            OLLAMA_API_KEY=other

            OPENROUTER_API_KEY=abc123
            DSH_MODEL=nemotron
            """
        XCTAssertEqual(try DotEnv.value(for: "OPENROUTER_API_KEY", in: text), "abc123")
    }

    func testItAcceptsExportAndSpacesAroundTheEquals() throws {
        XCTAssertEqual(try DotEnv.value(for: "K", in: "export K=abc"), "abc")
        XCTAssertEqual(try DotEnv.value(for: "K", in: "  export   K = abc  "), "abc")
        XCTAssertEqual(try DotEnv.value(for: "K", in: "\tK=abc\t"), "abc")
    }

    func testItStripsMatchingQuotes() throws {
        XCTAssertEqual(try DotEnv.value(for: "K", in: #"K="abc""#), "abc")
        XCTAssertEqual(try DotEnv.value(for: "K", in: "K='abc'"), "abc")
        XCTAssertEqual(try DotEnv.value(for: "K", in: #"export K="abc" # the key"#), "abc")
    }

    func testAQuotedValueKeepsWhatLooksLikeAComment() throws {
        XCTAssertEqual(try DotEnv.value(for: "K", in: #"K="ab #c d""#), "ab #c d")
        XCTAssertEqual(try DotEnv.value(for: "K", in: "K='a=b'"), "a=b")
    }

    func testAnUnquotedValueEndsAtACommentAndKeepsAnEquals() throws {
        XCTAssertEqual(try DotEnv.value(for: "K", in: "K=abc # the key"), "abc")
        XCTAssertEqual(try DotEnv.value(for: "K", in: "K=abc#def"), "abc#def", "a # with no space before it is part of the value")
        XCTAssertEqual(try DotEnv.value(for: "K", in: "K=ab=cd"), "ab=cd")
    }

    func testACommentedOutKeyIsNotAKey() throws {
        XCTAssertNil(try DotEnv.value(for: "K", in: "# K=abc\n  #K=abc"))
    }

    func testAnotherKeyThatStartsWithTheNameIsNotTheKey() throws {
        XCTAssertNil(try DotEnv.value(for: "K", in: "K_OLD=abc\nKK=abc"))
    }

    func testAnEmptyValueIsNoKey() throws {
        XCTAssertNil(try DotEnv.value(for: "K", in: "K="))
        XCTAssertNil(try DotEnv.value(for: "K", in: #"K="""#))
        XCTAssertNil(try DotEnv.value(for: "K", in: "K=   "))
    }

    func testTheLastAssignmentWins() throws {
        XCTAssertEqual(try DotEnv.value(for: "K", in: "K=old\nK=new"), "new")
    }

    func testWindowsLineEndingsAreNotPartOfTheValue() throws {
        XCTAssertEqual(try DotEnv.value(for: "K", in: "A=1\r\nK=abc\r\n"), "abc")
    }

    func testAMissingKeyIsNil() throws {
        XCTAssertNil(try DotEnv.value(for: "K", in: ""))
        XCTAssertNil(try DotEnv.value(for: "K", in: "OTHER=abc"))
    }

    /// A value whose quote never closes is a mistake in the file, not an absent key: it is said, without the value.
    func testAnUnclosedQuoteIsAnErrorThatDoesNotQuoteTheValue() {
        XCTAssertThrowsError(try DotEnv.value(for: "K", in: #"K="secret-value"#)) { error in
            XCTAssertEqual((error as? LinkCError), .parse("K has a quote that is never closed"))
            XCTAssertFalse(String(describing: error).contains("secret-value"))
        }
    }

    // MARK: - The reset

    private func utc(_ text: String) throws -> Date {
        try XCTUnwrap(ISO8601DateFormatter().date(from: text), text)
    }

    func testTheDayResetsAtTheNextUTCMidnight() throws {
        let reset = OpenRouterUsageReader.nextUTCMidnight(after:)
        XCTAssertEqual(reset(try utc("2026-12-11T14:00:00Z")), try utc("2026-12-12T00:00:00Z"))
        XCTAssertEqual(reset(try utc("2026-12-11T23:59:59Z")), try utc("2026-12-12T00:00:00Z"))
        XCTAssertEqual(reset(try utc("2026-12-11T00:00:01Z")), try utc("2026-12-12T00:00:00Z"))
    }

    func testMidnightItselfResetsAtTheNextOne() throws {
        XCTAssertEqual(OpenRouterUsageReader.nextUTCMidnight(after: try utc("2026-12-11T00:00:00Z")),
                       try utc("2026-12-12T00:00:00Z"), "the reset is after now, never now")
    }

    func testTheResetCrossesAMonthAndAYear() throws {
        XCTAssertEqual(OpenRouterUsageReader.nextUTCMidnight(after: try utc("2026-11-30T12:00:00Z")),
                       try utc("2026-12-01T00:00:00Z"))
        XCTAssertEqual(OpenRouterUsageReader.nextUTCMidnight(after: try utc("2026-12-31T12:00:00Z")),
                       try utc("2027-01-01T00:00:00Z"))
    }

    // MARK: - The read

    /// What a reader asked of its fetch, and what the fetch answers.
    private final class Fetches: @unchecked Sendable {
        private let lock = NSLock()
        private var _requests: [URLRequest] = []
        private let answer: @Sendable (URLRequest) throws -> (Data, Int)

        init(_ answer: @escaping @Sendable (URLRequest) throws -> (Data, Int)) { self.answer = answer }

        convenience init(body: String, status: Int = 200) {
            self.init { _ in (Data(body.utf8), status) }
        }

        var requests: [URLRequest] { lock.withLock { _requests } }

        var fetch: OpenRouterUsageReader.Fetch {
            { [self] request in
                lock.withLock { _requests.append(request) }
                let (data, status) = try answer(request)
                let url = try XCTUnwrap(request.url)
                return (data, try XCTUnwrap(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
            }
        }
    }

    private func envFile(_ text: String?) throws -> URL {
        let url = dir.appendingPathComponent(".env")
        if let text { try text.write(to: url, atomically: true, encoding: .utf8) }
        return url
    }

    private func read(_ fetches: Fetches, env: String? = nil, defaultEnv: Bool = true) async throws -> AgentUsage {
        let file = try envFile(defaultEnv ? (env ?? "OPENROUTER_API_KEY=\(key)\n") : env)
        return await OpenRouterUsageReader(envFile: file, fetch: fetches.fetch).read(now: now)
    }

    private func fixture() throws -> String {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "usage-openrouter-key", withExtension: "json"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    func testItReadsTodaysFreeRequestsFromTheKeyEndpoint() async throws {
        let usage = try await read(Fetches(body: try fixture()))

        XCTAssertFalse(usage.readFailed)
        XCTAssertNil(usage.unavailableReason)
        XCTAssertEqual(usage.agent, .dsh)
        XCTAssertEqual(usage.planType, "1000 free requests/day")
        XCTAssertEqual(usage.observedAt, now)
        XCTAssertEqual(usage.windows.count, 1)
        let window = try XCTUnwrap(usage.windows.first)
        XCTAssertEqual(window.label, "day")
        XCTAssertEqual(window.usedPercent, 3.2)
        XCTAssertEqual(window.requests, 32)
        XCTAssertEqual(window.requestLimit, 1000)
        XCTAssertEqual(window.resetsAt, try utc("2026-12-12T00:00:00Z"))
    }

    func testTheKeyGoesOnlyAsABearerHeaderToTheKeyEndpoint() async throws {
        let fetches = Fetches(body: try fixture())
        _ = try await read(fetches)

        XCTAssertEqual(fetches.requests.count, 1)
        let request = try XCTUnwrap(fetches.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://openrouter.ai/api/v1/key")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(key)")
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertNil(request.httpBody)
        XCTAssertFalse(request.url?.absoluteString.contains(key) ?? true, "never in the URL")
    }

    func testTheKeyIsReadAtEachPoll() async throws {
        let file = try envFile("OPENROUTER_API_KEY=first-key\n")
        let fetches = Fetches(body: try fixture())
        let reader = OpenRouterUsageReader(envFile: file, fetch: fetches.fetch)
        _ = await reader.read(now: now)
        try "OPENROUTER_API_KEY=second-key\n".write(to: file, atomically: true, encoding: .utf8)
        _ = await reader.read(now: now)
        XCTAssertEqual(fetches.requests.map { $0.value(forHTTPHeaderField: "Authorization") },
                       ["Bearer first-key", "Bearer second-key"])
    }

    func testAFullDayReadsAsFull() async throws {
        let usage = try await read(Fetches(body: #"{"data":{"free_model_daily_requests":{"used":1000,"limit":1000}}}"#))
        XCTAssertEqual(usage.windows.first?.usedPercent, 100)
    }

    func testUseBeyondTheLimitReadsAsFullNotMore() async throws {
        let usage = try await read(Fetches(body: #"{"data":{"free_model_daily_requests":{"used":1040,"limit":1000}}}"#))
        XCTAssertEqual(usage.windows.first?.usedPercent, 100)
        XCTAssertEqual(usage.windows.first?.requests, 1040)
    }

    func testNoEnvFileIsDshNotSetUpAndNothingIsSent() async throws {
        let fetches = Fetches(body: try fixture())
        let usage = try await read(fetches, env: nil, defaultEnv: false)
        XCTAssertFalse(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "no ~/.dsh/.env")
        XCTAssertTrue(usage.windows.isEmpty)
        XCTAssertTrue(fetches.requests.isEmpty)
    }

    func testAnEnvFileWithNoKeyIsDshNotSetUpAndNothingIsSent() async throws {
        let fetches = Fetches(body: try fixture())
        for text in ["", "OLLAMA_API_KEY=x\n", "# OPENROUTER_API_KEY=x\n", "OPENROUTER_API_KEY=\n"] {
            let usage = try await read(fetches, env: text)
            XCTAssertFalse(usage.readFailed, text)
            XCTAssertEqual(usage.unavailableReason, "no OPENROUTER_API_KEY in ~/.dsh/.env", text)
        }
        XCTAssertTrue(fetches.requests.isEmpty)
    }

    func testAnEnvFileThatCannotBeParsedIsAFailedReadThatDoesNotQuoteIt() async throws {
        let fetches = Fetches(body: try fixture())
        let usage = try await read(fetches, env: "OPENROUTER_API_KEY=\"\(key)\n")
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "OPENROUTER_API_KEY has a quote that is never closed")
        XCTAssertTrue(fetches.requests.isEmpty)
    }

    func testAnHTTPErrorIsAFailedReadWithTheStatusAndNeverTheKey() async throws {
        for status in [401, 403, 429, 500, 307] {
            // A body that echoes the key back, as an error page might.
            let usage = try await read(Fetches(body: #"{"error":{"message":"bad key \#(key)"}}"#, status: status))
            XCTAssertTrue(usage.readFailed, "\(status)")
            XCTAssertEqual(usage.unavailableReason, "OpenRouter answered HTTP \(status)")
        }
    }

    func testATransportErrorIsAFailedReadSaidByItsTypeNotItsText() async throws {
        let usage = try await read(Fetches { request in
            throw URLError(.timedOut, userInfo: [NSLocalizedDescriptionKey: "failed \(request.value(forHTTPHeaderField: "Authorization") ?? "")"])
        })
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "OpenRouter could not be reached: the request timed out (URLError -1001)")
        XCTAssertFalse(usage.unavailableReason?.contains(key) ?? true)
    }

    func testAnAnswerThatIsNotJSONIsAFailedRead() async throws {
        let usage = try await read(Fetches(body: "<html>bad gateway</html>"))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "OpenRouter's answer is not the JSON linkC expects")
    }

    func testAMissingFieldIsAFailedReadNamingIt() async throws {
        let cases: [(body: String, reason: String)] = [
            (#"{}"#, "OpenRouter's answer has no data.free_model_daily_requests"),
            (#"{"data":{}}"#, "OpenRouter's answer has no data.free_model_daily_requests"),
            (#"{"data":{"free_model_daily_requests":{"limit":1000}}}"#,
             "OpenRouter's answer has no data.free_model_daily_requests.used"),
            (#"{"data":{"free_model_daily_requests":{"used":3}}}"#,
             "OpenRouter's answer has no data.free_model_daily_requests.limit"),
        ]
        for (body, reason) in cases {
            let usage = try await read(Fetches(body: body))
            XCTAssertTrue(usage.readFailed, body)
            XCTAssertEqual(usage.unavailableReason, reason, body)
        }
    }

    func testAFieldOfTheWrongTypeIsAFailedRead() async throws {
        let usage = try await read(Fetches(body: #"{"data":{"free_model_daily_requests":{"used":"many","limit":1000}}}"#))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "OpenRouter's answer is not the JSON linkC expects")
    }

    /// A limit of 0 would divide by zero: it is a reading linkC cannot make, said so.
    func testALimitOfZeroIsAFailedReadNotADivision() async throws {
        for limit in ["0", "-5"] {
            let usage = try await read(Fetches(body: #"{"data":{"free_model_daily_requests":{"used":3,"limit":\#(limit)}}}"#))
            XCTAssertTrue(usage.readFailed, limit)
            XCTAssertTrue(usage.windows.isEmpty, limit)
            XCTAssertEqual(usage.unavailableReason, "OpenRouter's data.free_model_daily_requests.limit is \(limit), not above 0")
        }
    }

    func testANegativeUsedCountIsAFailedRead() async throws {
        let usage = try await read(Fetches(body: #"{"data":{"free_model_daily_requests":{"used":-1,"limit":1000}}}"#))
        XCTAssertTrue(usage.readFailed)
        XCTAssertEqual(usage.unavailableReason, "OpenRouter's data.free_model_daily_requests.used is -1, below 0")
    }
}
