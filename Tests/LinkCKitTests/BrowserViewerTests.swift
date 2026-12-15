import XCTest
@testable import LinkCKit

final class FakeDevToolsTransport: DevToolsTransport, @unchecked Sendable {
    var sent: [[String: Any]] = []
    var closed = false
    var onMessage: (@Sendable (Data) -> Void)?
    var onClose: (@Sendable (String) -> Void)?

    func start(onMessage: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (String) -> Void) {
        self.onMessage = onMessage
        self.onClose = onClose
    }

    func send(_ text: Data) {
        sent.append(try! XCTUnwrap(JSONSerialization.jsonObject(with: text) as? [String: Any]))
    }

    func close() { closed = true }

    func last(_ method: String) -> [String: Any]? { sent.last { $0["method"] as? String == method } }
    func all(_ method: String) -> [[String: Any]] { sent.filter { $0["method"] as? String == method } }
}

final class BrowserGeometryTests: XCTestCase {
    /// A wide page in a tall pane is letterboxed: scaled to the pane's width, centred top to bottom.
    func testAFrameIsScaledToFitAndCentredNeverStretched() {
        XCTAssertEqual(BrowserGeometry.fit(CGSize(width: 1280, height: 720), in: CGSize(width: 640, height: 600)),
                       CGRect(x: 0, y: 120, width: 640, height: 360))
        XCTAssertEqual(BrowserGeometry.fit(CGSize(width: 800, height: 1000), in: CGSize(width: 1000, height: 500)),
                       CGRect(x: 300, y: 0, width: 400, height: 500))
        XCTAssertEqual(BrowserGeometry.fit(.zero, in: CGSize(width: 10, height: 10)), .zero)
    }

    /// Pane points map to page CSS pixels through the letterboxed frame; the bars map to nothing.
    func testAPanePointMapsToThePagesCSSPixels() {
        let pane = CGSize(width: 640, height: 600)
        let page = CGSize(width: 1280, height: 720)
        XCTAssertEqual(BrowserGeometry.pagePoint(CGPoint(x: 0, y: 120), pane: pane, page: page), CGPoint(x: 0, y: 0))
        XCTAssertEqual(BrowserGeometry.pagePoint(CGPoint(x: 320, y: 300), pane: pane, page: page), CGPoint(x: 640, y: 360))
        XCTAssertEqual(BrowserGeometry.pagePoint(CGPoint(x: 640, y: 480), pane: pane, page: page), CGPoint(x: 1280, y: 720))
        XCTAssertNil(BrowserGeometry.pagePoint(CGPoint(x: 320, y: 100), pane: pane, page: page), "in the bar above the frame")
    }

    /// The screencast is asked for at most the pane's size in pixels: twice its points on a Retina screen.
    func testTheScreencastIsAskedForAtMostThePanesPixels() {
        XCTAssertEqual(BrowserGeometry.screencastSize(pane: CGSize(width: 640.4, height: 480), scale: 2).width, 1280)
        XCTAssertEqual(BrowserGeometry.screencastSize(pane: CGSize(width: 640.4, height: 480), scale: 2).height, 960)
        XCTAssertEqual(BrowserGeometry.screencastSize(pane: CGSize(width: 0, height: 0), scale: 1).width, 1)
    }
}

final class BrowserTargetLabelTests: XCTestCase {
    /// A page is labelled with the session its agent-browser session belongs to, else `(unknown)`.
    func testAPageIsLabelledByItsOwnersTitle() {
        let titles = ["S1": "audio pipeline", "S2": "checkout"]
        XCTAssertEqual(BrowserTargetLabel.owner(of: "T1", owners: ["T1": ["S1"]], titles: titles), "audio pipeline")
        XCTAssertEqual(BrowserTargetLabel.owner(of: "T2", owners: ["T2": ["S2", "S1"]], titles: titles), "audio pipeline, checkout")
        XCTAssertEqual(BrowserTargetLabel.owner(of: "T3", owners: ["T3": ["S9"]], titles: titles), "(unknown)")
        XCTAssertEqual(BrowserTargetLabel.owner(of: "T4", owners: [:], titles: titles), "(unknown)")
    }
}

@MainActor
final class BrowserViewerTests: XCTestCase {
    private var transport: FakeDevToolsTransport!
    private var clock = Date(timeIntervalSince1970: 1000)
    private var viewer: BrowserViewer!

    override func setUp() async throws {
        transport = FakeDevToolsTransport()
        viewer = BrowserViewer(now: { [unowned self] in self.clock })
        viewer.connect(transport: transport, screencast: BrowserGeometry.ScreencastSize(width: 1280, height: 960))
    }

    private func event(_ method: String, _ params: [String: Any], session: String? = nil) {
        var message: [String: Any] = ["method": method, "params": params]
        if let session { message["sessionId"] = session }
        viewer.receive(try! JSONSerialization.data(withJSONObject: message))
    }

    private func answer(_ request: [String: Any]?, _ result: [String: Any]) {
        guard let id = request?["id"] else { return XCTFail("no such request") }
        viewer.receive(try! JSONSerialization.data(withJSONObject: ["id": id, "result": result]))
    }

    private func page(_ id: String, title: String = "Example", url: String = "https://example.com/") {
        event("Target.targetCreated", ["targetInfo": ["targetId": id, "type": "page", "title": title, "url": url]])
    }

    /// Shows `T1`: discovered, attached, screencasting.
    private func showT1() {
        page("T1")
        answer(transport.last("Target.attachToTarget"), ["sessionId": "SESSION-1"])
    }

    func testConnectingWatchesTheTargetsAndShowsTheFirstPageAnAgentOpens() throws {
        XCTAssertEqual(transport.sent.first?["method"] as? String, "Target.setDiscoverTargets")
        XCTAssertEqual(viewer.connection, .open)

        event("Target.targetCreated", ["targetInfo": ["targetId": "W1", "type": "service_worker", "title": "", "url": ""]])
        page("T1")

        XCTAssertEqual(viewer.targets.map(\.id), ["T1"])
        XCTAssertEqual(viewer.selected, "T1")
        let attach = try XCTUnwrap(transport.last("Target.attachToTarget"))
        XCTAssertEqual(attach["params"] as? [String: AnyHashable], ["targetId": "T1", "flatten": true])

        answer(attach, ["sessionId": "SESSION-1"])

        let start = try XCTUnwrap(transport.last("Page.startScreencast"))
        XCTAssertEqual(start["sessionId"] as? String, "SESSION-1")
        XCTAssertEqual(start["params"] as? [String: AnyHashable], ["format": "jpeg", "quality": 80, "maxWidth": 1280, "maxHeight": 960])
        XCTAssertNil(transport.last("Emulation.setDeviceMetricsOverride"), "the page's own viewport is never changed")
    }

    /// Another page an agent opens while one shows is listed, not switched to.
    func testANewPageDoesNotTakeOverAPageAlreadyShown() {
        showT1()
        page("T2", title: "Other")
        XCTAssertEqual(viewer.selected, "T1")
        XCTAssertEqual(viewer.targets.map(\.title), ["Example", "Other"])
    }

    func testEachFrameIsShownAndAcknowledged() throws {
        showT1()
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xD9])
        event("Page.screencastFrame", ["data": jpeg.base64EncodedString(), "sessionId": 7,
                                       "metadata": ["deviceWidth": 1280, "deviceHeight": 720, "offsetTop": 0, "pageScaleFactor": 1]],
              session: "SESSION-1")

        XCTAssertEqual(viewer.frame?.jpeg, jpeg)
        XCTAssertEqual(viewer.frame?.page, CGSize(width: 1280, height: 720))
        let ack = try XCTUnwrap(transport.last("Page.screencastFrameAck"))
        XCTAssertEqual(ack["sessionId"] as? String, "SESSION-1")
        XCTAssertEqual(ack["params"] as? [String: Int], ["sessionId": 7])
    }

    /// A frame of a page no longer shown is neither drawn nor acknowledged.
    func testAFrameFromAnotherSessionIsNotShown() {
        showT1()
        event("Page.screencastFrame", ["data": "AA==", "sessionId": 1, "metadata": ["deviceWidth": 10, "deviceHeight": 10]],
              session: "OLD")
        XCTAssertNil(viewer.frame)
        XCTAssertNil(transport.last("Page.screencastFrameAck"))
    }

    /// A frame the old page sent before the switch is not acknowledged on its detached session, which
    /// Chrome would answer with "session not found".
    func testAFrameInFlightFromADetachedPageIsNotAcknowledged() {
        showT1()
        page("T2")
        viewer.select("T2")

        event("Page.screencastFrame", ["data": "AA==", "sessionId": 4, "metadata": ["deviceWidth": 10, "deviceHeight": 10]],
              session: "SESSION-1")

        XCTAssertNil(transport.last("Page.screencastFrameAck"))
        XCTAssertNil(viewer.frame)
    }

    /// An attach answered after another page was picked is detached at once, and its screencast never started.
    func testAnAttachAnsweredForAPageNoLongerPickedIsDetached() throws {
        showT1()
        page("T2")
        viewer.select("T2")
        let attachT2 = transport.last("Target.attachToTarget")
        viewer.select("T1")
        let attachT1 = transport.last("Target.attachToTarget")

        answer(attachT2, ["sessionId": "SESSION-2"])

        let detach = try XCTUnwrap(transport.last("Target.detachFromTarget"))
        XCTAssertEqual(detach["params"] as? [String: String], ["sessionId": "SESSION-2"])
        XCTAssertFalse(transport.all("Page.startScreencast").contains { $0["sessionId"] as? String == "SESSION-2" })
        answer(attachT1, ["sessionId": "SESSION-3"])
        XCTAssertEqual(transport.last("Page.startScreencast")?["sessionId"] as? String, "SESSION-3")
    }

    /// The error banner goes once another page is shown.
    func testAnErrorClearsWhenAnotherPageIsShown() {
        showT1()
        viewer.navigate(to: "example.org")
        viewer.receive(try! JSONSerialization.data(withJSONObject: ["id": transport.last("Page.navigate")!["id"]!,
                                                                     "error": ["code": -32000, "message": "nope"]]))
        XCTAssertNotNil(viewer.lastError)
        page("T2")

        viewer.select("T2")
        answer(transport.last("Target.attachToTarget"), ["sessionId": "SESSION-2"])

        XCTAssertNil(viewer.lastError)
    }

    /// The error banner goes once a navigation succeeds.
    func testAnErrorClearsWhenANavigationSucceeds() {
        showT1()
        viewer.navigate(to: "example.org")
        answer(transport.last("Page.navigate"), ["frameId": "F", "errorText": "net::ERR_NAME_NOT_RESOLVED"])
        XCTAssertNotNil(viewer.lastError)

        viewer.navigate(to: "example.com")
        answer(transport.last("Page.navigate"), ["frameId": "F", "loaderId": "L"])

        XCTAssertNil(viewer.lastError)
    }

    func testPickingAnotherPageStopsTheFirstScreencastAndAttachesToIt() throws {
        showT1()
        page("T2")

        viewer.select("T2")

        let stop = try XCTUnwrap(transport.last("Page.stopScreencast"))
        XCTAssertEqual(stop["sessionId"] as? String, "SESSION-1")
        XCTAssertEqual((transport.last("Target.attachToTarget")?["params"] as? [String: Any])?["targetId"] as? String, "T2")
        XCTAssertNil(viewer.frame)
    }

    func testTheShownPageClosingClearsItAndTheNextNewPageIsShown() {
        showT1()
        event("Page.screencastFrame", ["data": "AA==", "sessionId": 1, "metadata": ["deviceWidth": 10, "deviceHeight": 10]],
              session: "SESSION-1")

        event("Target.targetDestroyed", ["targetId": "T1"])
        XCTAssertNil(viewer.selected)
        XCTAssertNil(viewer.frame)

        page("T3")
        XCTAssertEqual(viewer.selected, "T3")
    }

    func testATitleOrURLChangeIsFollowed() {
        showT1()
        event("Target.targetInfoChanged", ["targetInfo": ["targetId": "T1", "type": "page", "title": "Docs", "url": "https://docs.example/"]])
        XCTAssertEqual(viewer.targets.first?.title, "Docs")
        XCTAssertEqual(viewer.url, "https://docs.example/")
    }

    /// A dropped socket is shown with its reason, and the last frame is not left up as if it were live.
    func testADroppedSocketSaysWhyAndShowsNoStaleFrame() {
        showT1()
        event("Page.screencastFrame", ["data": "AA==", "sessionId": 1, "metadata": ["deviceWidth": 10, "deviceHeight": 10]],
              session: "SESSION-1")

        viewer.transportClosed("Chrome closed the connection")

        XCTAssertEqual(viewer.connection, .failed("Chrome closed the connection"))
        XCTAssertNil(viewer.frame)
        XCTAssertTrue(viewer.targets.isEmpty)
    }

    func testAFailedCommandIsShown() {
        showT1()
        viewer.navigate(to: "example.org")
        let navigate = transport.last("Page.navigate")
        viewer.receive(try! JSONSerialization.data(withJSONObject: ["id": navigate!["id"]!, "error": ["code": -32000, "message": "Cannot navigate to invalid URL"]]))
        XCTAssertEqual(viewer.lastError, "Page.navigate failed: Cannot navigate to invalid URL")
    }

    // MARK: - Taking over

    func testAClickInTheFrameIsSentAtThePagesCSSPixelsAndMarksTheUserDriving() throws {
        showT1()
        event("Page.screencastFrame", ["data": "AA==", "sessionId": 1, "metadata": ["deviceWidth": 1280, "deviceHeight": 720]],
              session: "SESSION-1")

        viewer.mouse(.pressed, at: CGPoint(x: 320, y: 300), pane: CGSize(width: 640, height: 600), button: .left, clicks: 1, modifiers: 0)

        let mouse = try XCTUnwrap(transport.last("Input.dispatchMouseEvent"))
        XCTAssertEqual(mouse["sessionId"] as? String, "SESSION-1")
        XCTAssertEqual(mouse["params"] as? [String: AnyHashable],
                       ["type": "mousePressed", "x": 640.0, "y": 360.0, "button": "left", "clickCount": 1, "modifiers": 0])
        XCTAssertTrue(viewer.isDriving)
        clock = clock.addingTimeInterval(3.1)
        XCTAssertFalse(viewer.isDriving, "cleared 3 s after the last event")
    }

    func testTheWheelScrollsAndAPointInTheBarsSendsNothing() throws {
        showT1()
        event("Page.screencastFrame", ["data": "AA==", "sessionId": 1, "metadata": ["deviceWidth": 1280, "deviceHeight": 720]],
              session: "SESSION-1")

        viewer.mouse(.moved, at: CGPoint(x: 320, y: 10), pane: CGSize(width: 640, height: 600), button: .none, clicks: 0, modifiers: 0)
        XCTAssertNil(transport.last("Input.dispatchMouseEvent"))
        viewer.wheel(at: CGPoint(x: 320, y: 300), pane: CGSize(width: 640, height: 600), deltaX: 0, deltaY: 120)

        let wheel = try XCTUnwrap(transport.last("Input.dispatchMouseEvent")?["params"] as? [String: AnyHashable])
        XCTAssertEqual(wheel["type"], "mouseWheel")
        XCTAssertEqual(wheel["deltaY"], 120.0)
    }

    func testKeysAndTextGoToThePage() throws {
        showT1()
        viewer.key(.down, key: "Enter", code: "Enter", keyCode: 13, text: "\r", modifiers: 0)
        viewer.insertText("héllo")

        let key = try XCTUnwrap(transport.last("Input.dispatchKeyEvent")?["params"] as? [String: AnyHashable])
        XCTAssertEqual(key, ["type": "keyDown", "key": "Enter", "code": "Enter", "windowsVirtualKeyCode": 13, "text": "\r", "modifiers": 0])
        XCTAssertEqual(transport.last("Input.insertText")?["params"] as? [String: String], ["text": "héllo"])
    }

    func testTheBarNavigatesGoesBackAndForwardAndReloads() throws {
        showT1()
        viewer.navigate(to: "example.org")
        XCTAssertEqual(transport.last("Page.navigate")?["params"] as? [String: String], ["url": "https://example.org"])
        viewer.navigate(to: "http://localhost:3000")
        XCTAssertEqual(transport.last("Page.navigate")?["params"] as? [String: String], ["url": "http://localhost:3000"])

        viewer.reload()
        XCTAssertNotNil(transport.last("Page.reload"))

        viewer.goBack()
        answer(transport.last("Page.getNavigationHistory"), ["currentIndex": 1, "entries": [["id": 10], ["id": 11], ["id": 12]]])
        XCTAssertEqual(transport.last("Page.navigateToHistoryEntry")?["params"] as? [String: Int], ["entryId": 10])
        viewer.goForward()
        answer(transport.last("Page.getNavigationHistory"), ["currentIndex": 1, "entries": [["id": 10], ["id": 11], ["id": 12]]])
        XCTAssertEqual(transport.last("Page.navigateToHistoryEntry")?["params"] as? [String: Int], ["entryId": 12])
    }

    /// The tab disconnects while it is hidden: shown again, it goes back to the page that was picked.
    func testReconnectingShowsThePagePickedBefore() throws {
        showT1()
        page("T2")
        viewer.select("T2")
        answer(transport.last("Target.attachToTarget"), ["sessionId": "SESSION-2"])
        viewer.disconnect()

        transport = FakeDevToolsTransport()
        viewer.connect(transport: transport, screencast: BrowserGeometry.ScreencastSize(width: 1280, height: 960))
        page("T1")
        page("T2")

        XCTAssertEqual(viewer.selected, "T2")
        XCTAssertEqual((transport.last("Target.attachToTarget")?["params"] as? [String: Any])?["targetId"] as? String, "T2")
    }

    func testDisconnectingClosesTheSocket() {
        showT1()
        viewer.disconnect()
        XCTAssertTrue(transport.closed)
        XCTAssertEqual(viewer.connection, .closed)
        XCTAssertNil(viewer.frame)
    }
}
