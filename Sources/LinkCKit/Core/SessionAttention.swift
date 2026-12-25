import Foundation
import Observation

/// What a session row says on its right: its text, the tone the sidebar colors it by, and any coral dot.
/// Coral means the session wants you: blocked on a prompt, an error, or a finished turn nobody has looked at yet.
public struct SessionRowStatus: Equatable, Sendable {
    public enum Tone: Equatable, Sendable { case quiet, working, attention, error }

    public enum Marker: Equatable, Sendable { case none, dot, pingDot }

    public enum Format: Equatable, Sendable {
        case fixed(String)
        case age(prefix: String, since: Date)
        case elapsed(since: Date)
    }

    public let format: Format
    public let tone: Tone
    public let marker: Marker
    public let text: String
    /// An error that is a usage limit, not a failure. The words are display text, so views read this.
    public let isRateLimited: Bool

    public var isCoral: Bool { tone == .attention || tone == .error }

    public init(format: Format, tone: Tone, marker: Marker = .none, now: Date = Date(), isRateLimited: Bool = false) {
        self.format = format
        self.tone = tone
        self.marker = marker
        self.isRateLimited = isRateLimited
        self.text = Self.formatText(format: format, now: now)
    }

    public init(text: String, tone: Tone, marker: Marker = .none, isRateLimited: Bool = false) {
        self.format = .fixed(text)
        self.tone = tone
        self.marker = marker
        self.isRateLimited = isRateLimited
        self.text = text
    }

    /// `text` is derived from `format` and the clock, so it stays out of the comparison: an age
    /// label that nothing happened to is the same status every second.
    public static func == (lhs: SessionRowStatus, rhs: SessionRowStatus) -> Bool {
        lhs.format == rhs.format && lhs.tone == rhs.tone && lhs.marker == rhs.marker && lhs.isRateLimited == rhs.isRateLimited
    }

    public func text(now: Date) -> String {
        Self.formatText(format: format, now: now)
    }

    private static func formatText(format: Format, now: Date) -> String {
        switch format {
        case .fixed(let text):
            return text
        case .age(let prefix, let since):
            let age = AgeFormat.compact(from: since, to: now)
            return prefix.isEmpty ? age : "\(prefix) \(age)"
        case .elapsed(let since):
            return AgeFormat.elapsed(from: since, to: now)
        }
    }
}

/// Pure scheduling rule for age labels: ticks every 1.0s until since + 60s, then backs off to every 15.0s.
public enum AgeScheduleRule {
    /// Returns the next tick date after `current` for an age label whose countdown began at `since`.
    public static func nextTick(after current: Date, since: Date) -> Date {
        let boundary = since.addingTimeInterval(60.0)
        if current < boundary {
            let nextSecond = current.addingTimeInterval(1.0)
            return min(nextSecond, boundary)
        } else {
            return current.addingTimeInterval(15.0)
        }
    }
}

/// Remembers when each session was last on screen, so a finished turn reads coral only until the
/// user has looked at it (Codex's unread dot). In memory only: after a relaunch every restored
/// session restarts at `.starting`, so nothing from before the relaunch reads as unseen.
@MainActor
@Observable
public final class SessionAttention {
    public private(set) var lastSeen: [String: Date] = [:]

    public init() {}

    /// Record that `session` is on screen at `date`. Writes only when that changes the outcome —
    /// once per state — so a once-a-second caller does not re-render the sidebar every second.
    public func markSeen(_ session: Session, at date: Date) {
        markSeen(id: session.id, since: session.stateChangedAt, at: date)
    }

    /// The same for anything with an id and a time its state began, such as an agent in a terminal.
    public func markSeen(id: String, since: Date, at date: Date) {
        if (lastSeen[id] ?? .distantPast) < since {
            lastSeen[id] = date
        }
    }

    /// Forget sessions that no longer exist.
    public func retain(only ids: Set<String>) {
        for id in lastSeen.keys where !ids.contains(id) {
            lastSeen[id] = nil
        }
    }

    public func status(
        for session: Session, onScreen: Bool, rateLimited: Bool, limitedWork: String? = nil, subagents: Int, now: Date = Date()
    ) -> SessionRowStatus {
        Self.status(
            state: session.state, stateChangedAt: session.stateChangedAt, turnStartedAt: session.turnStartedAt,
            lastSeen: lastSeen[session.id], onScreen: onScreen, rateLimited: rateLimited,
            limitedWork: limitedWork, subagents: subagents, now: now)
    }

    /// The spec's state table. `lastSeen` is when the session was last on screen; `onScreen` is
    /// whether it is on screen right now; `subagents` is how many the session runs now. A session
    /// whose own turn ended while they run reads as working (`SessionWork`), with their count where
    /// its age would be. `limitedWork` is what became of a rate limited session's work (`LimitedWork`).
    public nonisolated static func status(
        state: SessionState, stateChangedAt: Date, turnStartedAt: Date, lastSeen: Date?, onScreen: Bool,
        rateLimited: Bool, limitedWork: String? = nil, subagents: Int, now: Date = Date()
    ) -> SessionRowStatus {
        if case .subagents(let running) = SessionWork.of(state: state, subagents: subagents) {
            return SessionRowStatus(format: .fixed(SessionWork.words(running)), tone: .working, marker: .none, now: now)
        }
        switch state {
        case .starting:
            return SessionRowStatus(format: .fixed("starting"), tone: .quiet, marker: .none, now: now)
        case .ready:
            return SessionRowStatus(format: .age(prefix: "", since: stateChangedAt), tone: .quiet, marker: .none, now: now)
        case .working:
            return SessionRowStatus(format: .elapsed(since: turnStartedAt), tone: .working, marker: .none, now: now)
        case .waitingPermission:
            return SessionRowStatus(format: .age(prefix: "", since: stateChangedAt), tone: .attention, marker: .pingDot, now: now)
        case .finished, .waitingIdle:
            let seen = onScreen || (lastSeen.map { $0 >= stateChangedAt } ?? false)
            return seen
                ? SessionRowStatus(format: .age(prefix: "", since: stateChangedAt), tone: .quiet, marker: .none, now: now)
                : SessionRowStatus(format: .age(prefix: "", since: stateChangedAt), tone: .attention, marker: .dot, now: now)
        case .error:
            return SessionRowStatus(
                format: .fixed(rateLimited ? LimitedWork.label(limitedWork) : "error"), tone: .error, marker: .none, now: now,
                isRateLimited: rateLimited)
        case .ended:
            return SessionRowStatus(format: .fixed("ended"), tone: .quiet, marker: .none, now: now)
        }
    }
}
