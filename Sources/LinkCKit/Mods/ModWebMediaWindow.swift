import Foundation

/// The files a mod's web page may load: those the newest published value names, and the last `limit` others
/// the mod asked for. Registering is never refused. Asking again for a path makes it the newest; when a new
/// path needs room, the one asked for longest ago that the page is not showing is let go and its address
/// stops working.
struct ModWebMediaWindow {
    static let limit = 2000

    /// What the page may load, by the token in its URL.
    private(set) var media: [String: ModWebMedia] = [:]
    private var tokens: [String: String] = [:]
    /// When each token was last asked for, counted in asks.
    private var asked: [String: Int] = [:]
    private var asks = 0
    /// The tokens the newest published value names.
    private var named: Set<String> = []
    private let limit: Int

    init(limit: Int = ModWebMediaWindow.limit) { self.limit = limit }

    /// Takes the value just published: the page shows or plays what it names, so those are never let go.
    mutating func keep(namedIn value: String) {
        named = Set(value.components(separatedBy: "media/").dropFirst().compactMap { after in
            // A mod may write a token's characters as percent escapes, to make the page load it anew.
            let token = String(after.prefix { $0.isHexDigit || $0 == "-" || $0 == "%" }).removingPercentEncoding
            return token.flatMap { media[$0] == nil ? nil : $0 }
        })
    }

    /// The token for this file's path. `isNew` says that `media` changed.
    mutating func token(for file: ModWebMedia) -> (token: String, isNew: Bool) {
        asks += 1
        if let token = tokens[file.path] {
            asked[token] = asks
            return (token, false)
        }
        let named = named
        while media.count - named.count >= limit,
              let oldest = asked.lazy.filter({ !named.contains($0.key) }).min(by: { $0.value < $1.value })?.key {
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
