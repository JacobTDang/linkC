import Foundation

/// How often one mod may put a message on screen: `count` in any `window` seconds. A message that is held
/// back does not count, so a mod that keeps calling is allowed again as soon as its old messages age out.
struct ModToastLimiter {
    let count: Int
    let window: TimeInterval
    private var shown: [String: [TimeInterval]] = [:]

    init(count: Int = 3, window: TimeInterval = 10) {
        self.count = count
        self.window = window
    }

    /// A mod that was loaded again starts with its whole allowance: whoever edits a mod sees what it says.
    mutating func forget(_ mod: String) { shown[mod] = nil }

    /// Whether `mod` may show a message at `now`, in seconds on a monotonic clock (a wall clock set back
    /// would give a mod a fresh allowance); when it may, this is recorded.
    mutating func allows(_ mod: String, at now: TimeInterval) -> Bool {
        var recent = (shown[mod] ?? []).filter { now - $0 < window }
        guard recent.count < count else {
            shown[mod] = recent
            return false
        }
        recent.append(now)
        shown[mod] = recent
        return true
    }
}
