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

    init(json: String?, media: [String: ModWebMedia]) {
        self.json = json
        self.media = media
    }

    func publish(_ json: String) {
        guard json != self.json else { return }
        revision += 1
        self.json = json
    }
}

/// Which published value one loaded page has been sent, so that it is sent each value once.
public struct ModWebDelivery {
    private var isLoaded = false
    private var sent: Int?

    public init() {}

    public mutating func loading() { isLoaded = false }

    /// A page that has loaded, or loaded again, has been sent nothing yet.
    public mutating func loaded() {
        isLoaded = true
        sent = nil
    }

    /// The JSON to send now; nil while the page loads, before the first publish, and when it has the newest.
    @MainActor public mutating func next(of page: ModWebPage) -> String? {
        guard isLoaded, let json = page.json, sent != page.revision else { return nil }
        sent = page.revision
        return json
    }
}
