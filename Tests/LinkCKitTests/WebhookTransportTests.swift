import XCTest
@testable import LinkCKit

/// An error whose text holds a webhook URL, as a URLError's can.
private struct LeakyError: Error, LocalizedError {
    var errorDescription: String? { "failed for https://discord.com/api/webhooks/1/secret-token" }
}

/// The real transport reports a failure by its type, never by its text, which can hold the webhook URL (spec §4.4).
final class WebhookTransportTests: XCTestCase {
    func testAURLErrorIsNamedByItsCode() {
        let url = URL(string: "https://discord.com/api/webhooks/1/secret-token")!
        let timedOut = URLError(.timedOut, userInfo: [
            NSURLErrorFailingURLErrorKey: url, NSURLErrorFailingURLStringErrorKey: url.absoluteString,
        ])
        XCTAssertEqual(URLSessionWebhookTransport.describe(timedOut), "the request timed out (URLError -1001)")
        XCTAssertEqual(URLSessionWebhookTransport.describe(URLError(.notConnectedToInternet)), "no internet connection (URLError -1009)")
        XCTAssertEqual(URLSessionWebhookTransport.describe(URLError(.networkConnectionLost)), "the connection was lost (URLError -1005)")
        XCTAssertEqual(URLSessionWebhookTransport.describe(URLError(.cannotFindHost)), "the host was not found (URLError -1003)")
        XCTAssertEqual(URLSessionWebhookTransport.describe(URLError(.cannotConnectToHost)), "could not connect (URLError -1004)")
        XCTAssertEqual(URLSessionWebhookTransport.describe(URLError(.secureConnectionFailed)), "URLError -1200")
    }

    func testAnyOtherErrorIsNamedByItsType() {
        XCTAssertEqual(URLSessionWebhookTransport.describe(LeakyError()), "LeakyError")
    }
}

/// A 3xx from a webhook URL is the answer: following it would send the post, and the webhook's token,
/// to a host the user never named.
final class RedirectBlockerTests: XCTestCase {
    func testARedirectIsNotFollowed() {
        let blocker = RedirectBlocker()
        let session = URLSession(configuration: .ephemeral)
        let task = session.dataTask(with: URL(string: "https://discord.test/api/webhooks/1/token")!)
        let response = HTTPURLResponse(
            url: URL(string: "https://discord.test/api/webhooks/1/token")!, statusCode: 308,
            httpVersion: nil, headerFields: ["Location": "https://elsewhere.test/"]
        )!
        let expectation = expectation(description: "redirect decision")
        var followed: URLRequest?

        blocker.urlSession(
            session, task: task, willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: "https://elsewhere.test/")!)
        ) { request in
            followed = request
            expectation.fulfill()
        }

        wait(for: [expectation], timeout: 1)
        XCTAssertNil(followed, "the post must not go to the redirect's host")
        task.cancel()
        session.invalidateAndCancel()
    }
}
