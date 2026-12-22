import Foundation
import os

/// Which process of each session is the running one. Every launch gets an id of its own, which the process carries
/// in its environment and its hooks send back, so what a replaced process still reports (its `SessionEnd` above all)
/// is told from what the new one does: both share the session's linkC id and its conversation.
///
/// Locked rather than on the main actor: the hook server asks on its own queue.
final class SessionLaunches: Sendable {
    static let environmentKey = "LINKC_LAUNCH"
    static let header = "X-LinkC-Launch"

    private let current = OSAllocatedUnfairLock<[String: String]>(initialState: [:])

    /// From now on `sessionId`'s process is the one launched as `launchId`; the one before it is replaced.
    func begin(_ launchId: String, of sessionId: String) {
        current.withLock { $0[sessionId] = launchId }
    }

    func forget(_ sessionId: String) {
        current.withLock { _ = $0.removeValue(forKey: sessionId) }
    }

    /// Whether `event` comes from a process of its session that has been replaced. An event that names no launch,
    /// or a session linkC knows no launch of, is not called stale.
    func isStale(_ event: HookEvent) -> Bool {
        guard let sessionId = event.linkcSessionId, let launchId = event.launchId,
              let running = current.withLock({ $0[sessionId] }) else { return false }
        return launchId != running
    }
}
