import Network
import XCTest
import os
@testable import LinkCKit

/// The Browser tab's long-lived DevTools socket, against a local WebSocket server.
final class DevToolsConnectionTests: XCTestCase {
    /// Echoes every message back, then once sends `extra`.
    private final class EchoServer: Sendable {
        let listener: NWListener
        private let queue = DispatchQueue(label: "devtools-connection-tests")
        let connections = OSAllocatedUnfairLock<[NWConnection]>(uncheckedState: [])

        init() throws {
            let parameters = NWParameters.tcp
            let socket = NWProtocolWebSocket.Options()
            socket.maximumMessageSize = 16 * 1024 * 1024
            parameters.defaultProtocolStack.applicationProtocols.insert(socket, at: 0)
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
            listener = try NWListener(using: parameters)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                self.connections.withLock { $0.append(connection) }
                connection.start(queue: self.queue)
                self.echo(connection)
            }
        }

        private func echo(_ connection: NWConnection) {
            connection.receiveMessage { [weak self] data, _, _, error in
                guard error == nil, let data, !data.isEmpty else { return connection.cancel() }
                let text = NWConnection.ContentContext(
                    identifier: "echo", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
                connection.send(content: data, contentContext: text, completion: .idempotent)
                self?.echo(connection)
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

        func dropAll() { connections.withLock { $0.forEach { $0.cancel() } } }

        func stop() {
            listener.cancel()
            dropAll()
        }
    }

    private final class Received: Sendable {
        let messages = OSAllocatedUnfairLock<[Data]>(initialState: [])
        let closes = OSAllocatedUnfairLock<[String]>(initialState: [])
    }

    func testMessagesGoBothWaysOnTheMainQueueAndScreencastSizedOnesArriveWhole() async throws {
        let server = try EchoServer()
        defer { server.stop() }
        let url = try await server.start()
        let received = Received()
        let echoed = expectation(description: "both echoes")
        echoed.expectedFulfillmentCount = 2
        let connection = DevToolsConnection(url: url)
        connection.start(onMessage: { data in
            XCTAssertTrue(Thread.isMainThread)
            received.messages.withLock { $0.append(data) }
            echoed.fulfill()
        }, onClose: { reason in received.closes.withLock { $0.append(reason) } })

        let small = Data(#"{"id":1,"method":"Target.setDiscoverTargets"}"#.utf8)
        let frame = Data(("{\"data\":\"" + String(repeating: "A", count: 3 * 1024 * 1024) + "\"}").utf8)
        connection.send(small)
        connection.send(frame)
        await fulfillment(of: [echoed], timeout: 5)

        XCTAssertEqual(received.messages.withLock { $0 }, [small, frame])
        connection.close()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(received.closes.withLock { $0 }, [], "closing it is not reported as a drop")
    }

    func testChromeDroppingTheSocketIsReportedOnce() async throws {
        let server = try EchoServer()
        defer { server.stop() }
        let url = try await server.start()
        let received = Received()
        let ready = expectation(description: "echo")
        let dropped = expectation(description: "drop")
        let connection = DevToolsConnection(url: url)
        connection.start(onMessage: { _ in ready.fulfill() }, onClose: { reason in
            received.closes.withLock { $0.append(reason) }
            dropped.fulfill()
        })
        connection.send(Data("{}".utf8))
        await fulfillment(of: [ready], timeout: 5)

        server.dropAll()

        await fulfillment(of: [dropped], timeout: 5)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(received.closes.withLock { $0.count }, 1)
    }

    func testAPortNothingListensOnIsReportedNotWaitedFor() async throws {
        let dropped = expectation(description: "refused")
        let connection = DevToolsConnection(url: try XCTUnwrap(URL(string: "ws://127.0.0.1:1/devtools/browser/x")))
        connection.start(onMessage: { _ in }, onClose: { reason in
            XCTAssertTrue(reason.contains("127.0.0.1:1"), reason)
            dropped.fulfill()
        })
        await fulfillment(of: [dropped], timeout: 5)
    }
}
