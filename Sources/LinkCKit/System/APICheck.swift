import Foundation
import Network
import os

/// Whether the API answers a connection, and how soon.
public enum APIReach: Equatable, Sendable {
    /// No answer yet.
    case checking
    case reached(milliseconds: Int)
    case unreachable
}

/// Opens a TCP connection, times it and closes it. Nothing is ever sent on it.
public struct APICheck: Sendable {
    private let host: String
    private let port: UInt16
    private let timeout: Duration

    public init(host: String = "api.anthropic.com", port: UInt16 = 443, timeout: Duration = .seconds(5)) {
        self.host = host
        self.port = port
        self.timeout = timeout
    }

    public func run() async -> APIReach {
        let queue = DispatchQueue(label: "com.linkc.apicheck", qos: .utility)
        let connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(integerLiteral: port), using: .tcp)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Every way out runs on `queue`, so the first one answers and the rest find it answered.
                let answered = OSAllocatedUnfairLock(initialState: false)
                let answer: @Sendable (APIReach) -> Void = { reach in
                    let first = answered.withLock { done in
                        defer { done = true }
                        return !done
                    }
                    guard first else { return }
                    connection.stateUpdateHandler = nil
                    connection.cancel()
                    continuation.resume(returning: reach)
                }
                let began = ContinuousClock.now
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        let took = (ContinuousClock.now - began) / .milliseconds(1)
                        answer(.reached(milliseconds: Int(took.rounded())))
                    // No route, no such name and a refusal all leave it waiting for the network to change.
                    case .waiting, .failed, .cancelled:
                        answer(.unreachable)
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
                queue.asyncAfter(deadline: .now() + timeout / .seconds(1)) { answer(.unreachable) }
            }
        } onCancel: {
            connection.cancel()
        }
    }
}
