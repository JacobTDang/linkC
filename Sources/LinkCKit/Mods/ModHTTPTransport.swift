import Foundation

/// `$.http.fetch` over `URLSession`: one ephemeral session per request, with no cookies, no cache and no
/// credential store, so nothing of linkC's or the system's is sent. Every redirect is held to the mod's
/// hosts, the body to the size limit (read as it arrives, not after), and the whole exchange to the time
/// limit.
public struct URLSessionModTransport: ModHTTPTransport {
    /// The session's configuration before linkC's settings go on it: tests add a `URLProtocol` here.
    private let baseConfiguration: @Sendable () -> URLSessionConfiguration

    public init(baseConfiguration: @escaping @Sendable () -> URLSessionConfiguration = { .ephemeral }) {
        self.baseConfiguration = baseConfiguration
    }

    public func send(
        _ request: ModHTTPRequest, limits: ModConnectorLimits, allowRedirect: @escaping @Sendable (URL) -> Bool
    ) async throws -> ModHTTPResponse {
        let configuration = baseConfiguration()
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = limits.fetchTimeout
        configuration.timeoutIntervalForResource = limits.fetchTimeout
        configuration.httpMaximumConnectionsPerHost = limits.fetchesInFlight

        var urlRequest = URLRequest(url: request.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: limits.fetchTimeout)
        urlRequest.httpMethod = request.method
        urlRequest.httpShouldHandleCookies = false
        for (name, value) in request.headers { urlRequest.setValue(value, forHTTPHeaderField: name) }
        urlRequest.httpBody = request.body

        let exchange = Exchange(host: request.url.host ?? "", limits: limits, allowRedirect: allowRedirect)
        let session = URLSession(configuration: configuration, delegate: exchange, delegateQueue: nil)
        // The session holds its delegate until it is invalidated: this ends both, whatever happened.
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                exchange.start(session.dataTask(with: urlRequest), continuation: continuation)
            }
        } onCancel: {
            exchange.cancel()
        }
    }

    /// One request and what came of it. URLSession calls it on its own queue, the cancel comes from another
    /// task, so its state is under a lock.
    private final class Exchange: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let host: String
        private let limits: ModConnectorLimits
        private let allowRedirect: @Sendable (URL) -> Bool
        private let lock = NSLock()
        private var continuation: CheckedContinuation<ModHTTPResponse, Error>?
        private var task: URLSessionDataTask?
        private var response: HTTPURLResponse?
        private var body = Data()
        /// Why linkC stopped the request, when it did: said in place of URLSession's "cancelled".
        private var stopped: ModFailure?

        init(host: String, limits: ModConnectorLimits, allowRedirect: @escaping @Sendable (URL) -> Bool) {
            self.host = host
            self.limits = limits
            self.allowRedirect = allowRedirect
        }

        func start(_ task: URLSessionDataTask, continuation: CheckedContinuation<ModHTTPResponse, Error>) {
            let cancelledFirst: Bool = lock.withLock {
                self.task = task
                self.continuation = continuation
                return stopped != nil
            }
            if cancelledFirst { task.cancel() } else { task.resume() }
        }

        func cancel() { stop(ModFailure(message: "cancelled: the mod stopped")) }

        /// Stops the request with `failure` as its outcome (the first reason given wins).
        private func stop(_ failure: ModFailure) {
            let task: URLSessionDataTask? = lock.withLock {
                if stopped == nil { stopped = failure }
                return self.task
            }
            task?.cancel()
        }

        private var limitMessage: String {
            "the response from \(host) is over the \(limits.fetchBodyLimit / 1_048_576) MB limit"
        }

        func urlSession(
            _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
            completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
        ) {
            guard let http = response as? HTTPURLResponse else {
                stop(ModFailure(message: "\(host) did not answer over HTTP"))
                completionHandler(.cancel)
                return
            }
            if response.expectedContentLength > Int64(limits.fetchBodyLimit) {
                stop(ModFailure(message: limitMessage))
                completionHandler(.cancel)
                return
            }
            lock.withLock { self.response = http }
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            let over: Bool = lock.withLock {
                body.append(data)
                return body.count > limits.fetchBodyLimit
            }
            if over { stop(ModFailure(message: limitMessage)) }
        }

        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            guard let target = request.url, allowRedirect(target) else {
                let named = request.url.map { $0.host ?? $0.absoluteString } ?? "nowhere"
                stop(ModFailure(message: "\(host) redirected to \(named), which is not an https host in mod.json's \"net\" list"))
                completionHandler(nil)
                return
            }
            completionHandler(request)
        }

        /// Only the server's certificate is looked at, the system's way. Any other challenge (a password, a
        /// client certificate) is refused: linkC answers none for a mod.
        func urlSession(
            _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
            completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
        ) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
                completionHandler(.performDefaultHandling, nil)
            } else {
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            let (continuation, stopped, response, body) = lock.withLock {
                let taken = self.continuation
                self.continuation = nil
                return (taken, self.stopped, self.response, self.body)
            }
            guard let continuation else { return }
            if let stopped {
                continuation.resume(throwing: stopped)
            } else if let error {
                continuation.resume(throwing: describe(error))
            } else if let response {
                var headers: [String: String] = [:]
                for (key, value) in response.allHeaderFields {
                    guard let name = key as? String else { continue }
                    headers[name.lowercased()] = "\(value)"
                }
                continuation.resume(returning: ModHTTPResponse(status: response.statusCode, headers: headers, body: body))
            } else {
                continuation.resume(throwing: ModFailure(message: "\(host) sent no response"))
            }
        }

        private func describe(_ error: Error) -> ModFailure {
            if let error = error as? URLError, error.code == .timedOut {
                return ModFailure(message: "\(host) did not finish within \(limits.fetchTimeout.formatted()) s")
            }
            return ModFailure(message: "could not reach \(host): \(error.localizedDescription)")
        }
    }
}
