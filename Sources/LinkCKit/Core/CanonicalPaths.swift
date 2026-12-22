import Foundation

/// Folder lookups kept for a moment. A view body or a relay pass asks for the same few folders many times over,
/// on the main thread, and each lookup opens the folder. Only a folder that was found is kept: one that is not
/// there yet counts as soon as it is made.
final class CanonicalPaths: @unchecked Sendable {
    private let keepFor: TimeInterval
    private let limit: Int
    private let now: () -> TimeInterval
    private let resolve: (String) -> String?
    private let lock = NSLock()
    private var found: [String: (path: String, at: TimeInterval)] = [:]

    init(keepFor: TimeInterval, limit: Int = 512, now: @escaping () -> TimeInterval, resolve: @escaping (String) -> String?) {
        self.keepFor = keepFor
        self.limit = limit
        self.now = now
        self.resolve = resolve
    }

    var count: Int { lock.withLock { found.count } }

    func path(_ path: String) -> String? {
        let time = now()
        if let kept = lock.withLock({ found[path] }), time - kept.at < keepFor { return kept.path }
        let resolved = resolve(path)
        lock.withLock {
            if found.count >= limit { found.removeAll(keepingCapacity: true) }
            found[path] = resolved.map { ($0, time) }
        }
        return resolved
    }
}
