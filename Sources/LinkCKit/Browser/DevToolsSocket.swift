import Foundation
import Network
import os

/// One call on Chrome's DevTools socket.
///
/// On Network.framework, not `URLSessionWebSocketTask`: URLSession never frees a WebSocket task,
/// however it is closed (macOS 26.5: 800 calls left 800 alive, also with a session of their own that
/// was invalidated). linkC makes a call per project on every sweep, which grew to gigabytes in days.
enum DevToolsSocket {
    /// Sends `method` on a new connection to `socket` and returns Chrome's reply to it, skipping the
    /// events Chrome sends meanwhile. The connection is closed however the call ends.
    /// `onConnection` is a test seam: it sees the connection before it starts.
    static func call(
        _ method: String, on socket: URL, timeout: TimeInterval,
        onConnection: (NWConnection) -> Void = { _ in }
    ) async throws -> Data {
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let connection = NWConnection(to: .url(socket), using: parameters)
        onConnection(connection)
        let call = Call(method: method, connection: connection)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { call.start($0, timeout: timeout) }
        } onCancel: {
            call.finish(.failure(CancellationError()))
        }
    }

    private final class Call: Sendable {
        private struct State {
            var continuation: CheckedContinuation<Data, any Error>?
            /// How the call ended, also when that came before the continuation did.
            var result: Result<Data, any Error>?
            var timer: DispatchWorkItem?
        }

        private let method: String
        private let connection: NWConnection
        private let queue = DispatchQueue(label: "com.linkc.devtools-socket")
        private let state = OSAllocatedUnfairLock(uncheckedState: State())

        init(method: String, connection: NWConnection) {
            self.method = method
            self.connection = connection
        }

        func start(_ continuation: CheckedContinuation<Data, any Error>, timeout: TimeInterval) {
            let method = method
            let timer = DispatchWorkItem { [weak self] in
                self?.finish(.failure(LinkCError.process("Chrome did not answer \(method) within \(timeout.formatted()) seconds")))
            }
            let ended = state.withLockUnchecked { state -> Result<Data, any Error>? in
                guard state.result == nil else { return state.result }
                state.continuation = continuation
                state.timer = timer
                return nil
            }
            if let ended {
                continuation.resume(with: ended)
                return
            }
            // The connection holds its handler, and the handler this call, until `finish` clears it.
            connection.stateUpdateHandler = { update in
                switch update {
                case .ready: self.send()
                // A local port nothing listens on is reported as waiting for one to appear.
                case .waiting(let error), .failed(let error): self.finish(.failure(error))
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout, execute: timer)
            // Cancelled between the check above and the start: the handler set since must go too.
            if state.withLockUnchecked({ $0.result != nil }) { close() }
        }

        private func send() {
            let text = NWConnection.ContentContext(
                identifier: "call", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
            connection.send(
                content: Data(#"{"id":1,"method":"\#(method)"}"#.utf8), contentContext: text,
                completion: .contentProcessed { error in
                    if let error { self.finish(.failure(error)) }
                })
            receive()
        }

        private func receive() {
            connection.receiveMessage { data, _, _, error in
                if let error {
                    self.finish(.failure(error))
                    return
                }
                guard let data, !data.isEmpty else {
                    self.finish(.failure(LinkCError.process("Chrome closed the connection before answering \(self.method)")))
                    return
                }
                do {
                    let reply = try JSONSerialization.jsonObject(with: data) as? [String: Any]
                    if reply?["id"] as? Int == 1 {
                        self.finish(.success(data))
                    } else if self.state.withLockUnchecked({ $0.result == nil }) {
                        self.receive()
                    }
                } catch {
                    self.finish(.failure(error))
                }
            }
        }

        /// The first end counts; whatever the closing connection reports after it is ignored.
        func finish(_ result: Result<Data, any Error>) {
            let ended = state.withLockUnchecked { state -> State? in
                guard state.result == nil else { return nil }
                let before = state
                state.result = result
                state.continuation = nil
                state.timer = nil
                return before
            }
            guard let ended else { return }
            ended.timer?.cancel()
            close()
            ended.continuation?.resume(with: result)
        }

        private func close() {
            connection.stateUpdateHandler = nil
            connection.cancel()
        }
    }
}

/// The Browser tab's DevTools socket, open for as long as the tab shows.
///
/// On Network.framework for the reason `DevToolsSocket` gives: a URLSession WebSocket is never freed.
public final class DevToolsConnection: DevToolsTransport, @unchecked Sendable {
    /// Screencast frames are JPEGs in base64, larger than Network.framework's default message limit.
    static let maximumMessageSize = 64 * 1024 * 1024

    private let url: URL
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "com.linkc.devtools-connection")
    /// Cleared on close, so nothing is reported after it.
    private let handlers = OSAllocatedUnfairLock<(message: @Sendable (Data) -> Void, close: @Sendable (String) -> Void)?>(
        uncheckedState: nil)

    public init(url: URL) {
        self.url = url
        let parameters = NWParameters.tcp
        parameters.preferNoProxies = true
        let socket = NWProtocolWebSocket.Options()
        socket.maximumMessageSize = Self.maximumMessageSize
        parameters.defaultProtocolStack.applicationProtocols.insert(socket, at: 0)
        connection = NWConnection(to: .url(url), using: parameters)
    }

    public func start(onMessage: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (String) -> Void) {
        handlers.withLockUnchecked { $0 = (onMessage, onClose) }
        let address = "\(url.host ?? "?"):\(url.port.map(String.init) ?? "?")"
        connection.stateUpdateHandler = { [weak self] update in
            switch update {
            case .ready: self?.receive()
            // A local port nothing listens on is reported as waiting for one to appear.
            case .waiting(let error), .failed(let error):
                self?.ended("Chrome's DevTools socket at \(address) cannot be reached — \(error.localizedDescription)")
            default: break
            }
        }
        connection.start(queue: queue)
    }

    public func send(_ text: Data) {
        let context = NWConnection.ContentContext(identifier: "devtools", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: text, contentContext: context, completion: .contentProcessed { [weak self] error in
            if let error { self?.ended("Chrome's DevTools socket refused a message — \(error.localizedDescription)") }
        })
    }

    public func close() {
        handlers.withLockUnchecked { $0 = nil }
        connection.stateUpdateHandler = nil
        connection.cancel()
    }

    private func receive() {
        connection.receiveMessage { [weak self] data, _, _, error in
            guard let self else { return }
            if let error {
                return self.ended("Chrome's DevTools socket failed — \(error.localizedDescription)")
            }
            guard let data, !data.isEmpty else { return self.ended("Chrome closed the DevTools socket") }
            if let onMessage = self.handlers.withLockUnchecked({ $0?.message }) {
                DispatchQueue.main.async { onMessage(data) }
            }
            self.receive()
        }
    }

    /// The first end is reported; the connection is closed with it.
    private func ended(_ reason: String) {
        guard let onClose = handlers.withLockUnchecked({ state -> (@Sendable (String) -> Void)? in
            defer { state = nil }
            return state?.close
        }) else { return }
        connection.stateUpdateHandler = nil
        connection.cancel()
        DispatchQueue.main.async { onClose(reason) }
    }
}
