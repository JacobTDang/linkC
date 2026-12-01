import Network
import XCTest
import os
@testable import LinkCKit

/// One DevTools call over a WebSocket, against a local server.
final class DevToolsSocketTests: XCTestCase {
    /// A WebSocket server that answers the first message on each connection with `replies`.
    private final class Server: Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "devtools-socket-tests")
        private let open = OSAllocatedUnfairLock<[NWConnection]>(uncheckedState: [])
        let closed = OSAllocatedUnfairLock(initialState: 0)

        init(replies: [String]) throws {
            let parameters = NWParameters.tcp
            parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.open.withLock { $0.append(connection) }
                connection.start(queue: self.queue)
                self.serve(connection, replies: replies)
            }
        }

        private func serve(_ connection: NWConnection, replies: [String]) {
            connection.receiveMessage { [weak self] data, _, _, error in
                guard error == nil, data?.isEmpty == false else {
                    self?.closed.withLock { $0 += 1 }
                    connection.cancel()
                    return
                }
                for reply in replies {
                    let text = NWConnection.ContentContext(
                        identifier: "reply", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
                    connection.send(content: Data(reply.utf8), contentContext: text, completion: .idempotent)
                }
                self?.serve(connection, replies: [])
            }
        }

        func start() async throws -> URL {
            let ready = OSAllocatedUnfairLock(initialState: false)
            listener.stateUpdateHandler = { if case .ready = $0 { ready.withLock { $0 = true } } }
            listener.start(queue: queue)
            let deadline = Date().addingTimeInterval(5)
            while !ready.withLock({ $0 }), Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
            return try XCTUnwrap(URL(string: "ws://127.0.0.1:\(try XCTUnwrap(listener.port).rawValue)/devtools/browser/x"))
        }

        func stop() {
            listener.cancel()
            open.withLock { $0.forEach { $0.cancel() } }
        }
    }

    private final class WeakConnection: Sendable {
        private let held: OSAllocatedUnfairLock<Weak>
        private struct Weak { weak var connection: NWConnection? }
        init(_ connection: NWConnection) { held = OSAllocatedUnfairLock(uncheckedState: Weak(connection: connection)) }
        var isAlive: Bool { held.withLock { $0.connection != nil } }
    }

    func testTheReplyToTheCallIsReturnedPastChromesEvents() async throws {
        let server = try Server(replies: [#"{"method":"Target.event"}"#, #"{"id":1,"result":{"ok":true}}"#])
        let url = try await server.start()
        defer { server.stop() }

        let reply = try await DevToolsSocket.call("Target.getTargets", on: url, timeout: 5)

        XCTAssertEqual(String(decoding: reply, as: UTF8.self), #"{"id":1,"result":{"ok":true}}"#)
    }

    /// linkC calls this every sweep for every project, so a connection that outlives its call is a leak
    /// that grows for as long as the app runs.
    func testEveryConnectionIsClosedAndFreedAfterItsCall() async throws {
        let server = try Server(replies: [#"{"id":1,"result":{}}"#])
        let url = try await server.start()
        defer { server.stop() }
        let made = OSAllocatedUnfairLock<[WeakConnection]>(initialState: [])

        for _ in 0..<50 {
            _ = try await DevToolsSocket.call("Target.getTargets", on: url, timeout: 5) { connection in
                let weak = WeakConnection(connection)
                made.withLock { $0.append(weak) }
            }
        }

        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline,
              made.withLock({ $0.contains { $0.isAlive } }) || server.closed.withLock({ $0 }) < 50 {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(made.withLock { $0.count }, 50)
        XCTAssertEqual(made.withLock { $0.filter(\.isAlive).count }, 0)
        XCTAssertEqual(server.closed.withLock { $0 }, 50)
    }

    func testACallThatIsNeverAnsweredTimesOutAndFreesItsConnection() async throws {
        let server = try Server(replies: [])
        let url = try await server.start()
        defer { server.stop() }
        let made = OSAllocatedUnfairLock<WeakConnection?>(initialState: nil)

        do {
            _ = try await DevToolsSocket.call("Target.getTargets", on: url, timeout: 0.2) { connection in
                let weak = WeakConnection(connection)
                made.withLock { $0 = weak }
            }
            XCTFail("expected a timeout")
        } catch {
            XCTAssertTrue(String(describing: error).contains("did not answer Target.getTargets"), "\(error)")
        }
        let deadline = Date().addingTimeInterval(5)
        while made.withLock({ $0?.isAlive == true }), Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(made.withLock { $0?.isAlive }, false)
    }

    func testARefusedConnectionFailsAtOnceNotAtTheTimeout() async throws {
        let server = try Server(replies: [])
        let url = try await server.start()
        server.stop()
        try await Task.sleep(for: .milliseconds(100))
        let began = Date()

        do {
            _ = try await DevToolsSocket.call("Target.getTargets", on: url, timeout: 30)
            XCTFail("expected a refusal")
        } catch {
            XCTAssertLessThan(Date().timeIntervalSince(began), 10)
        }
    }

    func testCancellingTheTaskEndsTheCall() async throws {
        let server = try Server(replies: [])
        let url = try await server.start()
        defer { server.stop() }
        let began = Date()

        let call = Task { try await DevToolsSocket.call("Target.getTargets", on: url, timeout: 30) }
        try await Task.sleep(for: .milliseconds(100))
        call.cancel()

        let result = await call.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }
        XCTAssertLessThan(Date().timeIntervalSince(began), 10)
    }
}
