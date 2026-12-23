import XCTest
import Darwin
import Network
import os
@testable import LinkCKit

/// Whether a TCP connection opens, against servers on this Mac only.
final class APICheckTests: XCTestCase {
    /// A TCP socket on a free loopback port; it listens with room for one waiting connection when asked to.
    private func loopbackSocket(listening: Bool) throws -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        try XCTSkipIf(descriptor < 0, "no socket")
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        XCTAssertTrue(bound)
        if listening { XCTAssertEqual(listen(descriptor, 1), 0) }
        return (descriptor, UInt16(bigEndian: address.sin_port))
    }

    func testAListeningServerIsReachedAndTimed() async throws {
        let server = try loopbackSocket(listening: true)
        defer { close(server.descriptor) }
        let reach = await APICheck(host: "127.0.0.1", port: server.port).run()
        guard case .reached(let milliseconds) = reach else { return XCTFail("\(reach)") }
        XCTAssertTrue((0..<5000).contains(milliseconds), "\(milliseconds) ms")
    }

    func testAClosedPortIsUnreachableAtOnce() async throws {
        // Bound and closed again: nothing listens there.
        let server = try loopbackSocket(listening: false)
        close(server.descriptor)
        let began = ContinuousClock.now
        let reach = await APICheck(host: "127.0.0.1", port: server.port).run()
        XCTAssertEqual(reach, .unreachable)
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(4), "a refusal does not wait for the timeout")
    }

    func testAServerThatNeverAnswersIsUnreachableAfterTheTimeout() async throws {
        // A full queue drops the next connection's first packet, so it hangs.
        let server = try loopbackSocket(listening: true)
        defer { close(server.descriptor) }
        let filler = await APICheck(host: "127.0.0.1", port: server.port).run()
        guard case .reached = filler else { return XCTFail("the queue was not filled: \(filler)") }
        let began = ContinuousClock.now
        let reach = await APICheck(host: "127.0.0.1", port: server.port, timeout: .milliseconds(300)).run()
        XCTAssertEqual(reach, .unreachable)
        let took = ContinuousClock.now - began
        XCTAssertGreaterThanOrEqual(took, .milliseconds(300), "it was the timeout, not a refusal")
        XCTAssertLessThan(took, .seconds(5))
    }

    func testACancelledCheckEndsAtOnce() async throws {
        let server = try loopbackSocket(listening: true)
        defer { close(server.descriptor) }
        _ = await APICheck(host: "127.0.0.1", port: server.port).run()   // fills the queue
        let began = ContinuousClock.now
        let check = Task { await APICheck(host: "127.0.0.1", port: server.port, timeout: .seconds(30)).run() }
        try await Task.sleep(for: .milliseconds(100))
        check.cancel()
        _ = await check.value
        XCTAssertLessThan(ContinuousClock.now - began, .seconds(5))
    }
}
