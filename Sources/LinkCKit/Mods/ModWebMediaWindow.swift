import Foundation

/// The files a mod's web page may load: the last `limit` paths the mod asked for. Registering is never refused.
/// Asking again for a path makes it the newest, so what a mod goes on publishing stays; when a new path needs
/// room, the one asked for longest ago is let go and its address stops working.
struct ModWebMediaWindow {
    static let limit = 2000

    /// What the page may load, by the token in its URL.
    private(set) var media: [String: ModWebMedia] = [:]
    private var tokens: [String: String] = [:]
    /// When each token was last asked for, counted in asks.
    private var asked: [String: Int] = [:]
    private var asks = 0
    private let limit: Int

    init(limit: Int = ModWebMediaWindow.limit) { self.limit = limit }

    /// The token for this file's path. `isNew` says that `media` changed.
    mutating func token(for file: ModWebMedia) -> (token: String, isNew: Bool) {
        asks += 1
        if let token = tokens[file.path] {
            asked[token] = asks
            return (token, false)
        }
        if media.count >= limit, let oldest = asked.min(by: { $0.value < $1.value })?.key {
            asked[oldest] = nil
            if let gone = media.removeValue(forKey: oldest) { tokens[gone.path] = nil }
        }
        let token = UUID().uuidString.lowercased()
        media[token] = file
        tokens[file.path] = token
        asked[token] = asks
        return (token, true)
    }
}
