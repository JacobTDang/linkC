import Foundation
import Observation

/// Something linkC tells the user as it happens: a card in the panel's corner, or a macOS notification.
public struct LinkCAlert: Identifiable, Equatable, Sendable {
    /// The session's id for an alert about a session, so its next one takes this one's place.
    public let id: String
    /// The session a click opens.
    public let sessionId: String?
    public let tone: LinkCEvent.Tone
    public let title: String
    public let body: String
    /// Where it comes from: the agent and the project's folder.
    public let context: String?

    public init(id: String, sessionId: String?, tone: LinkCEvent.Tone, title: String, body: String, context: String?) {
        self.id = id
        self.sessionId = sessionId
        self.tone = tone
        self.title = title
        self.body = body
        self.context = context
    }
}

/// The cards in the panel's top right corner, newest first. Each goes by itself after a while, but not while the
/// pointer is on them. One that asks something of the user and is about no session stays until it is dismissed: a
/// session that needs you is also in the attention list, and that alert is nowhere else.
@MainActor
@Observable
public final class CornerAlerts {
    public static let maxVisible = 3
    public static let brief: Duration = .seconds(6)
    public static let long: Duration = .seconds(12)

    private var alerts: [LinkCAlert] = []

    public var visible: [LinkCAlert] { Array(alerts.prefix(Self.maxVisible)) }
    public var hiddenCount: Int { max(0, alerts.count - Self.maxVisible) }

    /// The pointer is on the cards.
    @ObservationIgnored public var isHeld = false {
        didSet {
            guard !isHeld, !overdue.isEmpty else { return }
            overdue.forEach(dismiss)
        }
    }
    /// The cards whose time ran out under the pointer.
    @ObservationIgnored private var overdue: Set<String> = []
    /// Which showing of a card a clock was started for: an older one's clock leaves a newer card alone.
    @ObservationIgnored private var showings: [String: Int] = [:]
    @ObservationIgnored private var lastShowing = 0
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void

    public init(sleep: @escaping @Sendable (Duration) async -> Void = { duration in
        // A cancelled sleep only ends the wait early; the showing still decides.
        try? await Task.sleep(for: duration)
    }) {
        self.sleep = sleep
    }

    public func show(_ alert: LinkCAlert) {
        dismiss(alert.id)
        alerts.insert(alert, at: 0)
        lastShowing += 1
        let showing = lastShowing
        showings[alert.id] = showing
        guard let life = Self.life(of: alert) else { return }
        let sleep = self.sleep
        Task { @MainActor [weak self] in
            await sleep(life)
            guard let self, self.showings[alert.id] == showing else { return }
            if self.isHeld { self.overdue.insert(alert.id) } else { self.dismiss(alert.id) }
        }
    }

    public func dismiss(_ id: String) {
        overdue.remove(id)
        guard showings.removeValue(forKey: id) != nil else { return }
        alerts.removeAll { $0.id == id }
    }

    /// How long a card shows; nil for one that stays.
    private static func life(of alert: LinkCAlert) -> Duration? {
        let asksOfYou = alert.tone == .needsYou || alert.tone == .failed
        if alert.sessionId == nil { return asksOfYou ? nil : long }
        return asksOfYou ? long : brief
    }
}
