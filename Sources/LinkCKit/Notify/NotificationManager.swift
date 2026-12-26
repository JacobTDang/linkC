import Foundation
import UserNotifications

/// Delivery seam for `NotificationManager` — the only way it reaches the outside world.
/// Test code supplies a `RecordingSink`; the running app supplies `UNNotificationSink`.
public protocol NotificationSink: Sendable {
    func deliver(id: String, title: String, body: String)
}

/// Wraps `UNUserNotificationCenter`. Everything that touches the real notification
/// center lives here, isolated from `NotificationManager`'s testable logic.
///
/// Not exercised by unit tests: `swift test` runs outside a proper app bundle, and
/// `UNUserNotificationCenter` requires one — these paths are manually verified instead
/// (see NotifyTests.swift and the task report).
public final class UNNotificationSink: NSObject, NotificationSink, UNUserNotificationCenterDelegate, @unchecked Sendable {
    private static let sessionIdUserInfoKey = "linkcSessionId"

    /// linkC's notifications make no sound.
    static let authorization: UNAuthorizationOptions = [.alert]
    static let presentation: UNNotificationPresentationOptions = [.banner]

    private let center: UNUserNotificationCenter

    /// Invoked off the main actor — `UNUserNotificationCenterDelegate` callbacks aren't
    /// actor-isolated — with the session id carried in the notification's `userInfo`.
    /// Wired up by `NotificationManager`; not part of the public seam.
    var onActivate: (@Sendable (String) -> Void)?

    public override init() {
        center = .current()
        super.init()
        center.delegate = self
    }

    public func deliver(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.userInfo = [Self.sessionIdUserInfoKey: id]
        // nil trigger => deliver immediately.
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        center.add(request) { error in
            if let error {
                // deliver() can't throw (it's the public seam NotificationManager depends
                // on), so failures are logged rather than swallowed silently.
                NSLog("linkC: failed to deliver notification for session %@: %@", id, String(describing: error))
            }
        }
    }

    /// Asks the user to allow linkC's notifications.
    func requestAuthorization() async {
        do {
            _ = try await center.requestAuthorization(options: Self.authorization)
        } catch {
            NSLog("linkC: notification authorization request failed: %@", String(describing: error))
        }
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if let id = response.notification.request.content.userInfo[Self.sessionIdUserInfoKey] as? String {
            onActivate?(id)
        }
        completionHandler()
    }

    /// Without this, macOS suppresses the banner while linkC — a backgrounded
    /// menu-bar utility that is always "foreground" in the sense UN cares about — is
    /// running, which is the only time it would ever post one.
    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(Self.presentation)
    }
}

/// Turns a session's new state into notification copy, dedupes rapid repeats of the
/// same (session, state), and hands delivery off to a `NotificationSink`.
@MainActor
public final class NotificationManager {
    private let sink: NotificationSink
    private let unSink: UNNotificationSink?
    private let now: () -> Date
    private let coalesceInterval: TimeInterval
    private var lastDelivery: [String: (state: SessionState, at: Date)] = [:]

    /// Invoked with a session id when the user clicks a notification.
    public var onActivate: ((String) -> Void)?

    /// Shows an alert in the panel, and says whether it did: one it does not show is a macOS notification.
    public var showsInPanel: ((LinkCAlert) -> Bool)?

    /// Told every event linkC posts, for Discord (spec 2026-11-05 §2). The app wires it to its
    /// `DiscordNotifier`.
    public var onEvent: ((LinkCEvent) -> Void)?

    public init(
        sink: NotificationSink = UNNotificationSink(),
        now: @escaping () -> Date = Date.init,
        coalesceInterval: TimeInterval = 2.0
    ) {
        self.sink = sink
        self.now = now
        self.coalesceInterval = coalesceInterval
        let unSink = sink as? UNNotificationSink
        self.unSink = unSink
        unSink?.onActivate = { [weak self] id in
            Task { @MainActor in
                self?.onActivate?(id)
            }
        }
    }

    /// Asks the user to allow notifications. A no-op unless wired to the real
    /// `UNNotificationSink` — with a test sink this never touches
    /// `UNUserNotificationCenter`.
    public func requestAuthorization() async {
        await unSink?.requestAuthorization()
    }

    /// Human-readable copy for a session's current state (pure; testable).
    public nonisolated static func message(for session: Session) -> String? {
        words(for: session.state).map { "\(session.title) · \($0)" }
    }

    private nonisolated static func words(for state: SessionState) -> String? {
        switch state {
        case .finished: return "finished"
        case .waitingPermission: return "needs permission"
        case .waitingIdle: return "waiting for input"
        case .error: return "ended with an error"
        default: return nil
        }
    }

    /// Hands an alert to the panel, or to macOS in `title` and `body` when the panel does not show it.
    private func deliver(_ alert: LinkCAlert, title: String, body: String) {
        if showsInPanel?(alert) == true { return }
        sink.deliver(id: alert.id, title: title, body: body)
    }

    private nonisolated static func folderName(_ path: String) -> String { (ProjectPath.canonical(path) as NSString).lastPathComponent }

    /// Post a notification describing the session's new state. Does nothing if the
    /// state has no associated copy. Dedupes: if the same session id was already posted
    /// in the same state within `coalesceInterval`, this call is skipped; otherwise it's
    /// recorded and handed to the sink.
    public func post(session: Session) {
        guard let words = Self.words(for: session.state), let body = Self.message(for: session) else { return }
        let timestamp = now()
        if let last = lastDelivery[session.id],
           last.state == session.state,
           timestamp.timeIntervalSince(last.at) < coalesceInterval {
            return
        }
        lastDelivery[session.id] = (state: session.state, at: timestamp)
        deliver(LinkCAlert(id: session.id, session: .init(id: session.id, state: session.state), tone: Self.tone(for: session.state), title: session.title, body: words,
                           context: "\(session.agentKind.shortName) · \(Self.folderName(session.cwd))"),
                title: "linkC", body: body)
        onEvent?(LinkCEvent(
            kind: .sessionState, tone: Self.tone(for: session.state),
            title: "\(session.agentKind.shortName) · \(body)", body: "",
            project: ProjectPath.canonical(session.cwd), at: timestamp))
    }

    /// Post a generic alert notification with an auto-generated identifier. `project` is the folder it
    /// concerns, which routes its Discord post; nil when it concerns none.
    public func post(title: String, body: String, project: String?, tone: LinkCEvent.Tone = .needsYou) {
        deliver(LinkCAlert(id: Self.newAlertId(), session: nil, tone: tone, title: Self.eventTitle(title), body: body,
                           context: project.map(Self.folderName)),
                title: title, body: body)
        onEvent?(LinkCEvent(kind: .alert, tone: tone, title: Self.eventTitle(title), body: body,
                            project: project.map(ProjectPath.canonical), at: now()))
    }

    /// An event for Discord only: task changes and closed workers, which would make macOS
    /// notifications noisy (spec §2).
    public func postEvent(_ event: LinkCEvent) {
        onEvent?(event)
    }

    /// An alert that is never forwarded to Discord: linkC's own word about itself, such as
    /// a webhook that stopped or an update notice.
    public func postLocal(title: String, body: String) {
        deliver(LinkCAlert(id: Self.newAlertId(), session: nil, tone: .info, title: Self.eventTitle(title), body: body, context: nil),
                title: title, body: body)
    }

    private static func newAlertId() -> String { "\(AppCoordinator.alertIdPrefix)\(UUID().uuidString)" }

    nonisolated static func tone(for state: SessionState) -> LinkCEvent.Tone {
        switch state {
        case .finished: .done
        case .waitingPermission, .waitingIdle: .needsYou
        case .error: .failed
        default: .info
        }
    }

    /// Discord posts as "linkC" already: the macOS title's "linkC: " prefix is dropped there.
    nonisolated static func eventTitle(_ title: String) -> String {
        title.hasPrefix("linkC: ") ? String(title.dropFirst("linkC: ".count)) : title
    }

    /// Drop a session's dedupe entry. Called when a session is removed/ended so the
    /// `lastDelivery` map doesn't grow unbounded over the app's lifetime.
    public func forget(_ id: String) {
        lastDelivery.removeValue(forKey: id)
    }
}
