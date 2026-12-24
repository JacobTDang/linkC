import Foundation
import Observation

/// Whether linkC opens at login, as macOS says. macOS answers through another process, which can take half a second
/// on a busy Mac, so it is asked off the main thread; what it said last shows until it has answered again.
@MainActor
@Observable
public final class LoginItemStatus {
    /// nil until macOS has answered once.
    public private(set) var isEnabled: Bool?
    public private(set) var isChanging = false

    @ObservationIgnored private let read: @Sendable () -> Bool
    @ObservationIgnored private let write: @Sendable (Bool) async throws -> Void
    /// Counts reads and changes: only the answer to the latest one is kept.
    @ObservationIgnored private var latest = 0

    public init(read: @escaping @Sendable () -> Bool, write: @escaping @Sendable (Bool) async throws -> Void) {
        self.read = read
        self.write = write
    }

    public func refresh() async {
        latest += 1
        let asked = latest
        let read = read
        let answer = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: read()) }
        }
        if asked == latest { isEnabled = answer }
    }

    /// Shows `enabled` at once, asks macOS for it, and ends on what macOS then says, whether it agreed or threw.
    public func set(_ enabled: Bool) async throws {
        latest += 1
        isChanging = true
        isEnabled = enabled
        let outcome: Result<Void, any Error>
        do { outcome = .success(try await write(enabled)) } catch { outcome = .failure(error) }
        await refresh()
        isChanging = false
        try outcome.get()
    }
}
