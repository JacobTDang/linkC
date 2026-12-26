import Foundation
import Observation

/// Something linkC tells the user as it happens: a card in the panel's corner, or a macOS notification.
public struct LinkCAlert: Identifiable, Equatable, Sendable {
    public struct Subject: Equatable, Sendable {
        public let id: String
        public let state: SessionState
    }

    /// The session's id for an alert about a session, so its next one takes this one's place.
    public let id: String
    /// The session it is about, which a click opens, and the state it reports.
    public let session: Subject?
    public let tone: LinkCEvent.Tone
    public let title: String
    public let body: String
    /// Where it comes from: the agent and the project's folder.
    public let context: String?

    public init(id: String, session: Subject?, tone: LinkCEvent.Tone, title: String, body: String, context: String?) {
        self.id = id
        self.session = session
        self.tone = tone
        self.title = title
        self.body = body
        self.context = context
    }
}

/// The cards in the panel's top right corner, newest first. Each goes by itself once it could be seen for a while: its
/// time runs only while it is in view on a panel that shows, and not while the pointer is on the cards or the user is away from the Mac. One
/// that asks something of the user and is about no session stays until it is dismissed: a session that needs you is
/// also in the attention list, and that alert is nowhere else.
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
            guard !isHeld else { return }
            overdue.forEach(dismiss)
        }
    }
    /// The panel shows, and the cards with it. Hiding it stops every clock; each card has its whole time again after.
    @ObservationIgnored public var isOnScreen = true {
        didSet {
            guard isOnScreen != oldValue else { return }
            if !isOnScreen {
                for alert in alerts { stopClock(of: alert.id) }
                // A window that goes from under the pointer does not say the pointer left it.
                isHeld = false
            }
            followView()
        }
    }
    /// The cards whose time ran out under the pointer.
    @ObservationIgnored private var overdue: Set<String> = []
    /// The clock of each card in view. A card that leaves the view, or is replaced, leaves its clock behind.
    @ObservationIgnored private var clocks: [String: Int] = [:]
    @ObservationIgnored private var lastClock = 0
    @ObservationIgnored private let idleTime: @MainActor () -> Duration
    @ObservationIgnored private let sleep: @Sendable (Duration) async -> Void

    /// `idleTime` is how long the Mac has had no input.
    public init(
        idleTime: @escaping @MainActor () -> Duration,
        sleep: @escaping @Sendable (Duration) async -> Void = { duration in
            // Nothing cancels these sleeps; one that ends early only shortens a card's stay.
            try? await Task.sleep(for: duration)
        }
    ) {
        self.idleTime = idleTime
        self.sleep = sleep
    }

    public func show(_ alert: LinkCAlert) {
        forget(alert.id)
        alerts.insert(alert, at: 0)
        followView()
    }

    public func dismiss(_ id: String) {
        forget(id)
        followView()
    }

    /// Puts away the cards that are out of date: their session is in another state now, or gone.
    public func keepCurrent(_ states: [String: SessionState]) {
        for alert in alerts {
            guard let session = alert.session else { continue }
            let isCurrent = switch (session.state, states[session.id]) {
            // A session that finished waits for input next, and linkC makes one whose turn failed ready again
            // (`sampleAgentStates`). Nothing new happened in either.
            case (.finished, .waitingIdle), (.error, .ready): true
            case (let reported, let now): now == reported
            }
            if !isCurrent { dismiss(alert.id) }
        }
    }

    private func forget(_ id: String) {
        stopClock(of: id)
        alerts.removeAll { $0.id == id }
    }

    private func stopClock(of id: String) {
        clocks[id] = nil
        overdue.remove(id)
    }

    /// Starts the clock of each card that came into view, and stops those of the cards pushed out of it.
    private func followView() {
        for alert in alerts.dropFirst(Self.maxVisible) { stopClock(of: alert.id) }
        guard isOnScreen else { return }
        for alert in visible where clocks[alert.id] == nil { startClock(of: alert) }
    }

    private func startClock(of alert: LinkCAlert) {
        guard let life = Self.life(of: alert) else { return }
        lastClock += 1
        let clock = lastClock
        clocks[alert.id] = clock
        let sleep = self.sleep
        Task { @MainActor [weak self] in
            var wasAway = false
            while true {
                await sleep(life)
                guard let self, self.clocks[alert.id] == clock else { return }
                // No input since the card came: nobody may have seen it. Once there is, it gets its time again.
                let isAway = self.idleTime() >= life
                if !isAway, !wasAway { break }
                wasAway = isAway
            }
            guard let self else { return }
            if self.isHeld { self.overdue.insert(alert.id) } else { self.dismiss(alert.id) }
        }
    }

    /// How long a card shows; nil for one that stays.
    private static func life(of alert: LinkCAlert) -> Duration? {
        let asksOfYou = alert.tone == .needsYou || alert.tone == .failed
        if alert.session == nil { return asksOfYou ? nil : long }
        return asksOfYou ? long : brief
    }
}
