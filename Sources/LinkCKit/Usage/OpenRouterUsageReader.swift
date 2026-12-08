import Foundation

/// Reads how many of OpenRouter's free-model requests dsh's key has used today, from
/// `GET https://openrouter.ai/api/v1/key`: its `data.free_model_daily_requests` is `used`, `limit` and
/// `remaining` for the day.
///
/// The key is read from `OPENROUTER_API_KEY` in dsh's own `.env` at each read, sent as a bearer token to that
/// one URL, and dropped with the request: linkC keeps only the numbers. It is never stored, logged, or put in
/// a reason: every failure here is said by status or field name, never by the request or the answer's text.
public struct OpenRouterUsageReader: Sendable {
    /// Sends one request and returns the answer. Injected, so a test never touches the network.
    public typealias Fetch = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    static let url = URL(string: "https://openrouter.ai/api/v1/key")!
    private static let keyName = "OPENROUTER_API_KEY"
    private static let timeout: TimeInterval = 10

    private let envFile: URL
    private let fetch: Fetch

    /// `envFile` is dsh's `~/.dsh/.env`.
    public init(envFile: URL, fetch: @escaping Fetch = OpenRouterUsageReader.live) {
        self.envFile = envFile
        self.fetch = fetch
    }

    /// One session for the life of the app, ephemeral and with no redirects: a redirect would carry the key
    /// to a host linkC never named. A new session per read would leak one each time.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: RedirectBlocker(), delegateQueue: nil)
    }()

    public static let live: Fetch = { request in
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw LinkCError.process("the answer was not HTTP") }
        return (data, http)
    }

    public func read(now: Date = Date()) async -> AgentUsage {
        let text: String
        do {
            text = try String(contentsOf: envFile, encoding: .utf8)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .unavailable(.dsh, reason: "no ~/.dsh/.env")
        } catch {
            return .unavailable(.dsh, reason: "~/.dsh/.env could not be read: \(error.localizedDescription)", failed: true)
        }
        let key: String
        do {
            guard let found = try DotEnv.value(for: Self.keyName, in: text) else {
                return .unavailable(.dsh, reason: "no \(Self.keyName) in ~/.dsh/.env")
            }
            key = found
        } catch {
            return .unavailable(.dsh, reason: error.localizedDescription, failed: true)
        }

        var request = URLRequest(url: Self.url)
        request.httpMethod = "GET"
        request.timeoutInterval = Self.timeout
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await fetch(request)
        } catch {
            return failed("OpenRouter could not be reached: \(URLSessionWebhookTransport.describe(error))")
        }
        guard (200..<300).contains(response.statusCode) else { return failed("OpenRouter answered HTTP \(response.statusCode)") }
        do {
            return try Self.parse(data, now: now)
        } catch let error as LinkCError {
            return failed(error.localizedDescription)
        } catch {
            return failed("OpenRouter's answer could not be read")
        }
    }

    private func failed(_ reason: String) -> AgentUsage { .unavailable(.dsh, reason: reason, failed: true) }

    private struct Answer: Decodable {
        struct Body: Decodable {
            struct Counter: Decodable {
                let used: Int?
                let limit: Int?
            }
            let freeModelDailyRequests: Counter?
        }
        let data: Body?
    }

    /// The day's reading from OpenRouter's answer, using only `data.free_model_daily_requests`.
    static func parse(_ data: Data, now: Date) throws -> AgentUsage {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let answer: Answer
        do {
            // Not the decoder's own error: it can quote the data.
            answer = try decoder.decode(Answer.self, from: data)
        } catch {
            throw LinkCError.parse("OpenRouter's answer is not the JSON linkC expects")
        }
        let field = "data.free_model_daily_requests"
        guard let counter = answer.data?.freeModelDailyRequests else {
            throw LinkCError.parse("OpenRouter's answer has no \(field)")
        }
        guard let used = counter.used else { throw LinkCError.parse("OpenRouter's answer has no \(field).used") }
        guard let limit = counter.limit else { throw LinkCError.parse("OpenRouter's answer has no \(field).limit") }
        guard limit > 0 else { throw LinkCError.parse("OpenRouter's \(field).limit is \(limit), not above 0") }
        guard used >= 0 else { throw LinkCError.parse("OpenRouter's \(field).used is \(used), below 0") }
        return AgentUsage(
            agent: .dsh,
            windows: [UsageWindow(label: "day", usedPercent: min(Double(used) / Double(limit) * 100, 100), tokens: nil,
                                  resetsAt: nextUTCMidnight(after: now), requests: used, requestLimit: limit)],
            planType: "\(limit) free requests/day", observedAt: now, unavailableReason: nil)
    }

    /// When the day's count starts over: the next 00:00 UTC after `now`, never `now` itself. A UTC day is
    /// always 86 400 s of the Unix clock, which has no leap seconds.
    ///
    /// The UTC midnight is linkC's assumption: OpenRouter's answer has no reset field to read the hour from.
    static func nextUTCMidnight(after now: Date) -> Date {
        let day: TimeInterval = 86_400
        return Date(timeIntervalSince1970: (now.timeIntervalSince1970 / day).rounded(.down) * day + day)
    }
}
