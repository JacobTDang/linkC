import Foundation
import os

/// Says each message once. A builder that runs in a view body on a timer would otherwise repeat the
/// same line on every tick; a bad value still reaches the log, once, with the value in it.
final class LogOnce: Sendable {
    static let shared = LogOnce()

    private let said = OSAllocatedUnfairLock<Set<String>>(initialState: [])
    private let write: @Sendable (String) -> Void

    init(write: @escaping @Sendable (String) -> Void = { NSLog("[linkC] %@", $0) }) {
        self.write = write
    }

    func say(_ message: String) {
        if said.withLock({ $0.insert(message).inserted }) { write(message) }
    }
}
