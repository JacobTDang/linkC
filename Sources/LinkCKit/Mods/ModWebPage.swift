import Foundation
import Observation

/// What a mod's web page is given while it runs: the value the mod published last and the files it registered.
/// It is apart from `ModSurface`, so a publish redraws the page's own view and nothing that lists surfaces.
@MainActor
@Observable
public final class ModWebPage {
    /// The published value as JSON text, the way the mod's own `JSON.stringify` wrote it and the page parses it:
    /// linkC never needs it decoded. Nil until the mod publishes.
    public private(set) var json: String?
    /// The files the page may load, by the token in their URL.
    @ObservationIgnored public internal(set) var media: [String: ModWebMedia]
    /// Counts the values, so a delivery can tell a new one without comparing the text.
    @ObservationIgnored fileprivate var revision = 0
    /// Called once the page is over: its mod was disabled, reloaded, unloaded or failed, and no view shows it. A page
    /// that was kept after its tab was left is closed then, so whoever keeps one must not hold this object.
    @ObservationIgnored public var onEnd: (@MainActor @Sendable () -> Void)?

    init(json: String?, media: [String: ModWebMedia]) {
        self.json = json
        self.media = media
    }

    deinit {
        guard let onEnd else { return }
        Task { @MainActor in onEnd() }
    }

    func publish(_ json: String) {
        guard json != self.json else { return }
        revision += 1
        self.json = json
    }
}

/// Which published value one loaded page has been sent, so that it is sent each value once, and none that nobody
/// would see: each one makes the page draw itself again.
public struct ModWebDelivery {
    /// Whether the page can be seen. While it cannot, what is published waits, and only the newest is sent after.
    public var isOnScreen = true
    private var isLoaded = false
    private var sent: Int?

    public init() {}

    public mutating func loading() { isLoaded = false }

    /// A page that has loaded, or loaded again, has been sent nothing yet.
    public mutating func loaded() {
        isLoaded = true
        sent = nil
    }

    /// The JSON to send now; nil while the page loads, before the first publish, when it has the newest, and off
    /// screen. A page that has nothing yet gets its first value there too, so it does not come up empty.
    @MainActor public mutating func next(of page: ModWebPage) -> String? {
        guard isLoaded, isOnScreen || sent == nil, let json = page.json, sent != page.revision else { return nil }
        sent = page.revision
        return json
    }
}

/// Whether a page whose browser process died under it is loaded again: once in half a minute, as WebKit does it by
/// itself, so a page that kills its process each time does not do so for ever.
public struct ModWebReloads {
    private static let interval: TimeInterval = 30
    private var last: TimeInterval?

    public init() {}

    public mutating func mayReload(at now: TimeInterval) -> Bool {
        if let last, now - last < Self.interval { return false }
        last = now
        return true
    }
}

/// The pages kept loaded after their tab was left, so that coming back does not start a browser process and load the
/// bundle again: the last few, for a while. It decides; what a page is, and closing the ones it returns, is the caller's.
public struct ModWebParking<Page> {
    private struct Parked {
        let generation: UUID
        let page: Page
        let expiry: TimeInterval
    }

    private let limit: Int
    private let lifetime: TimeInterval
    /// The one left longest ago first.
    private var parked: [Parked] = []

    public init(limit: Int, lifetime: TimeInterval) {
        self.limit = limit
        self.lifetime = lifetime
    }

    /// When the next page's time is up.
    public var nextExpiry: TimeInterval? { parked.first?.expiry }

    /// Keeps the page of the content with this generation. Returns the pages to close for it.
    public mutating func park(_ page: Page, as generation: UUID, at now: TimeInterval) -> [Page] {
        var closed = [take(generation)].compactMap { $0 }
        parked.append(Parked(generation: generation, page: page, expiry: now + lifetime))
        while parked.count > limit { closed.append(parked.removeFirst().page) }
        return closed
    }

    /// The kept page of this content, which is the caller's from here: to show again, or to close because the content
    /// is over. Nil when there is none.
    public mutating func take(_ generation: UUID) -> Page? {
        parked.firstIndex { $0.generation == generation }.map { parked.remove(at: $0).page }
    }

    /// The pages to close because their time is up.
    public mutating func expire(at now: TimeInterval) -> [Page] {
        let over = parked.prefix { $0.expiry <= now }
        parked.removeFirst(over.count)
        return over.map(\.page)
    }

    /// Every page, to close now.
    public mutating func removeAll() -> [Page] {
        defer { parked = [] }
        return parked.map(\.page)
    }
}
