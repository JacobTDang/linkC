import XCTest
@testable import LinkCKit

/// Where linkC's alerts go: a card in the panel's corner while the panel shows, else a macOS notification.
@MainActor
final class AlertRoutingTests: XCTestCase {
    private func session(state: SessionState) -> Session {
        Session(id: "L1", cwd: "/tmp/web-shop", title: "checkout", state: state)
    }

    func testAnAlertThePanelShowsIsNoMacNotification() {
        let sink = RecordingSink()
        let manager = NotificationManager(sink: sink, now: { Date(timeIntervalSince1970: 0) })
        var shown: [LinkCAlert] = []
        manager.showsInPanel = { shown.append($0); return true }
        manager.post(session: session(state: .waitingPermission))
        manager.post(title: "linkC: Codex Rate Limited", body: "until 5 PM", project: "/tmp/web-shop")
        manager.postLocal(title: "linkC update", body: "installed")
        XCTAssertEqual(sink.deliveries, [])
        XCTAssertEqual(shown.map(\.title), ["checkout", "Codex Rate Limited", "linkC update"])
        XCTAssertEqual(shown.map(\.body), ["needs permission", "until 5 PM", "installed"])
        XCTAssertEqual(shown.map(\.context), ["Claude · web-shop", "web-shop", nil])
        XCTAssertEqual(shown.map(\.tone), [.needsYou, .needsYou, .info])
        XCTAssertEqual(shown.map(\.session?.id), ["L1", nil, nil])
    }

    func testAnAlertThePanelDoesNotShowIsAMacNotificationAsBefore() {
        let sink = RecordingSink()
        let manager = NotificationManager(sink: sink, now: { Date(timeIntervalSince1970: 0) })
        manager.showsInPanel = { _ in false }
        manager.post(session: session(state: .finished))
        XCTAssertEqual(sink.deliveries, [.init(id: "L1", title: "linkC", body: "checkout · finished")])
    }

    func testDiscordHearsOfAnAlertThePanelShows() {
        let manager = NotificationManager(sink: RecordingSink(), now: { Date(timeIntervalSince1970: 0) })
        manager.showsInPanel = { _ in true }
        var heard: [String] = []
        manager.onEvent = { heard.append($0.title) }
        manager.post(session: session(state: .error))
        XCTAssertEqual(heard, ["Claude · checkout · ended with an error"])
    }

    func testNotificationsMakeNoSound() {
        XCTAssertFalse(UNNotificationSink.presentation.contains(.sound))
        XCTAssertFalse(UNNotificationSink.authorization.contains(.sound))
    }
}

/// The cards in the corner: which show, and when they go.
@MainActor
final class CornerAlertsTests: XCTestCase {
    /// Sleeps the test ends by hand, by how long each was to be.
    private final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var waiting: [(Duration, CheckedContinuation<Void, Never>)] = []
        var asked: [Duration] { lock.withLock { waiting.map(\.0) } }
        func sleep(_ duration: Duration) async { await withCheckedContinuation { done in lock.withLock { waiting.append((duration, done)) } } }
        func end(_ duration: Duration) {
            let due = lock.withLock { let due = waiting.filter { $0.0 == duration }; waiting.removeAll { $0.0 == duration }; return due }
            due.forEach { $0.1.resume() }
        }
    }

    private let clock = Clock()
    /// How long the Mac has had no key pressed and no pointer moved.
    private var idle: Duration = .zero

    private func alerts() -> CornerAlerts {
        let clock = clock
        return CornerAlerts(idleTime: { [unowned self] in idle }, sleep: { await clock.sleep($0) })
    }

    private func alert(_ id: String, tone: LinkCEvent.Tone = .done, session: Bool = true, state: SessionState = .finished) -> LinkCAlert {
        LinkCAlert(id: id, session: session ? .init(id: id, state: state) : nil, tone: tone, title: id, body: "finished", context: nil)
    }

    private func settle(until done: () -> Bool = { false }) async {
        for _ in 0..<200 where !done() { await Task.yield() }
    }

    func testTheNewestIsOnTopAndThreeShow() {
        let alerts = alerts()
        for id in ["a", "b", "c", "d", "e"] { alerts.show(alert(id)) }
        XCTAssertEqual(alerts.visible.map(\.id), ["e", "d", "c"])
        XCTAssertEqual(alerts.hiddenCount, 2)
    }

    func testASessionsNewAlertTakesThePlaceOfItsLast() {
        let alerts = alerts()
        alerts.show(alert("a"))
        alerts.show(alert("b"))
        alerts.show(alert("a", tone: .failed))
        XCTAssertEqual(alerts.visible.map(\.id), ["a", "b"])
        XCTAssertEqual(alerts.visible.first?.tone, .failed)
    }

    func testACardGoesByItselfAndOneThatNeedsYouStaysLonger() async {
        let alerts = alerts()
        alerts.show(alert("done"))
        alerts.show(alert("asks", tone: .needsYou))
        await settle { self.clock.asked.count == 2 }
        XCTAssertEqual(Set(clock.asked), [CornerAlerts.brief, CornerAlerts.long])
        clock.end(CornerAlerts.brief)
        await settle { alerts.visible.count == 1 }
        XCTAssertEqual(alerts.visible.map(\.id), ["asks"])
        clock.end(CornerAlerts.long)
        await settle { alerts.visible.isEmpty }
        XCTAssertEqual(alerts.visible, [])
    }

    func testAnOlderCardsClockDoesNotTakeTheNewOne() async {
        let alerts = alerts()
        alerts.show(alert("a"))
        await settle { self.clock.asked.count == 1 }
        alerts.show(alert("a", tone: .needsYou))
        await settle { self.clock.asked.count == 2 }
        clock.end(CornerAlerts.brief)
        await settle()
        XCTAssertEqual(alerts.visible.map(\.tone), [.needsYou])
    }

    func testAnAlertNothingElseKeepsStaysUntilItIsDismissed() async {
        let alerts = alerts()
        alerts.show(alert("limited", tone: .needsYou, session: false))
        alerts.show(alert("broken", tone: .failed, session: false))
        alerts.show(alert("update", tone: .info, session: false))
        await settle { self.clock.asked.count == 1 }
        await settle()
        XCTAssertEqual(clock.asked, [CornerAlerts.long], "only the one that asks nothing of you goes by itself")
        alerts.dismiss("limited")
        XCTAssertEqual(alerts.visible.map(\.id), ["update", "broken"])
    }

    func testCardsStayWhileThePointerIsOnThem() async {
        let alerts = alerts()
        alerts.show(alert("a"))
        await settle { self.clock.asked.count == 1 }
        alerts.isHeld = true
        clock.end(CornerAlerts.brief)
        await settle()
        XCTAssertEqual(alerts.visible.map(\.id), ["a"])
        alerts.isHeld = false
        XCTAssertEqual(alerts.visible, [], "its time was up")
    }

    func testACardOutOfViewKeepsItsWholeTimeForWhenItShows() async {
        let alerts = alerts()
        alerts.show(alert("a"))
        await settle { self.clock.asked.count == 1 }
        for id in ["b", "c", "d"] { alerts.show(alert(id, tone: .needsYou)) }
        await settle { self.clock.asked.count == 4 }
        clock.end(CornerAlerts.brief)
        await settle()
        XCTAssertEqual(alerts.hiddenCount, 1, "nobody could see it when its first clock ran out")
        alerts.dismiss("d")
        XCTAssertEqual(alerts.visible.map(\.id), ["c", "b", "a"])
        await settle { self.clock.asked.contains(CornerAlerts.brief) }
        clock.end(CornerAlerts.brief)
        await settle { alerts.visible.count == 2 }
        XCTAssertEqual(alerts.visible.map(\.id), ["c", "b"])
    }

    func testACardGoesOnceItsSessionHasMovedOn() {
        let alerts = alerts()
        alerts.show(alert("update", tone: .info, session: false))
        for id in ["asks", "answered", "done"] {
            alerts.show(alert(id, state: id == "done" ? .finished : .waitingPermission))
        }
        alerts.keepCurrent(["asks": .waitingPermission, "answered": .working, "done": .waitingIdle])
        XCTAssertEqual(alerts.visible.map(\.id), ["done", "asks", "update"], "a finished session that waits for you is still finished")
        alerts.keepCurrent(["done": .working])
        XCTAssertEqual(alerts.visible.map(\.id), ["update"], "a session that is gone has nothing to open")
    }

    func testAFailedTurnsCardStaysWhenLinkCMakesItsSessionReadyAgain() {
        let alerts = alerts()
        alerts.show(alert("broke", tone: .failed, state: .error))
        alerts.keepCurrent(["broke": .ready])
        XCTAssertEqual(alerts.visible.map(\.id), ["broke"])
        alerts.keepCurrent(["broke": .working])
        XCTAssertEqual(alerts.visible, [])
    }

    func testHiddenCardsKeepTheirWholeTimeForWhenThePanelIsBack() async {
        let alerts = alerts()
        alerts.show(alert("a"))
        await settle { self.clock.asked.count == 1 }
        alerts.isHeld = true
        alerts.isOnScreen = false
        XCTAssertFalse(alerts.isHeld, "a window that goes from under the pointer does not say the pointer left it")
        clock.end(CornerAlerts.brief)
        await settle()
        XCTAssertEqual(alerts.visible.map(\.id), ["a"])
        XCTAssertEqual(clock.asked, [], "no clock runs while the panel is hidden")
        alerts.isOnScreen = true
        await settle { self.clock.asked.count == 1 }
        clock.end(CornerAlerts.brief)
        await settle { alerts.visible.isEmpty }
        XCTAssertEqual(alerts.visible, [])
    }

    func testACardThatCameWhileYouWereAwayWaitsForYouAndThenShowsItsWholeTime() async {
        let alerts = alerts()
        idle = .seconds(600)
        alerts.show(alert("a"))
        for _ in 0..<3 {
            await settle { self.clock.asked.count == 1 }
            clock.end(CornerAlerts.brief)
            await settle { self.clock.asked.count == 1 }
            XCTAssertEqual(alerts.visible.map(\.id), ["a"])
        }
        idle = .zero
        clock.end(CornerAlerts.brief)
        await settle { self.clock.asked.count == 1 }
        XCTAssertEqual(alerts.visible.map(\.id), ["a"], "back only now: it has not been seen for long")
        clock.end(CornerAlerts.brief)
        await settle { alerts.visible.isEmpty }
        XCTAssertEqual(alerts.visible, [])
    }
}
