import CoreGraphics
import Foundation
import Observation

/// A long-lived connection to Chrome's browser DevTools socket: JSON text messages both ways.
public protocol DevToolsTransport: AnyObject {
    /// Opens it. `onMessage` gets every message Chrome sends, `onClose` why it ended; both on the main queue.
    func start(onMessage: @escaping @Sendable (Data) -> Void, onClose: @escaping @Sendable (String) -> Void)
    func send(_ text: Data)
    func close()
}

/// Where the page sits in the pane and how pane points map to it.
public enum BrowserGeometry {
    public struct ScreencastSize: Equatable, Sendable {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }
    }

    /// `content` scaled to fit `container`, centred: never stretched, never cropped.
    public static func fit(_ content: CGSize, in container: CGSize) -> CGRect {
        guard content.width > 0, content.height > 0, container.width > 0, container.height > 0 else { return .zero }
        let scale = min(container.width / content.width, container.height / content.height)
        let size = CGSize(width: content.width * scale, height: content.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// The page's CSS pixel under a pane point (origin top left); nil outside the page.
    public static func pagePoint(_ point: CGPoint, pane: CGSize, page: CGSize) -> CGPoint? {
        let shown = fit(page, in: pane)
        guard shown.width > 0, point.x >= shown.minX, point.x <= shown.maxX, point.y >= shown.minY, point.y <= shown.maxY else {
            return nil
        }
        let scale = page.width / shown.width
        return CGPoint(x: ((point.x - shown.minX) * scale).rounded(), y: ((point.y - shown.minY) * scale).rounded())
    }

    /// The largest frame worth asking Chrome for: the pane's size in pixels.
    public static func screencastSize(pane: CGSize, scale: CGFloat) -> ScreencastSize {
        ScreencastSize(width: max(1, Int((pane.width * scale).rounded(.down))), height: max(1, Int((pane.height * scale).rounded(.down))))
    }
}

/// How the picker names a page: by the sessions whose agents have it.
public enum BrowserTargetLabel {
    public static let unknown = "(unknown)"

    public static func owner(of target: String, owners: [String: Set<String>], titles: [String: String]) -> String {
        let names = (owners[target] ?? []).compactMap { titles[$0] }.sorted()
        return names.isEmpty ? unknown : names.joined(separator: ", ")
    }
}

/// The Browser tab's live view of one Chrome: its pages, the shown page's screencast, and input sent to it.
@MainActor
@Observable
public final class BrowserViewer {
    public enum Connection: Equatable {
        case closed
        case open
        case failed(String)
    }

    public struct Target: Equatable, Identifiable {
        public let id: String
        public var title: String
        public var url: String
    }

    public struct Frame: Equatable {
        public let jpeg: Data
        /// The page's size in CSS pixels.
        public let page: CGSize
    }

    public enum MouseKind: String {
        case pressed = "mousePressed"
        case released = "mouseReleased"
        case moved = "mouseMoved"
    }

    public enum MouseButton: String {
        case none, left, middle, right
    }

    public enum KeyKind: String {
        case down = "keyDown"
        case up = "keyUp"
        case rawDown = "rawKeyDown"
    }

    public static let drivingWindow: TimeInterval = 3

    public private(set) var connection: Connection = .closed
    public private(set) var targets: [Target] = []
    public private(set) var selected: String?
    public private(set) var frame: Frame?
    public private(set) var lastError: String?
    private var lastInput: Date?

    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private var transport: (any DevToolsTransport)?
    @ObservationIgnored private var screencast = BrowserGeometry.ScreencastSize(width: 1280, height: 800)
    /// The CDP session attached to the shown page.
    @ObservationIgnored private var session: String?
    /// The page shown before the socket closed: shown again once it is seen on the next connect.
    @ObservationIgnored private var wanted: String?
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var pending: [Int: (method: String, onResult: ([String: Any]) -> Void)] = [:]

    public init(now: @escaping () -> Date = Date.init) {
        self.now = now
    }

    /// The shown page's address.
    public var url: String { targets.first { $0.id == selected }?.url ?? "" }

    /// True for 3 s after the user's last input, so the agents' owner can see who is driving.
    public var isDriving: Bool {
        guard let lastInput else { return false }
        return now().timeIntervalSince(lastInput) < Self.drivingWindow
    }

    // MARK: - Connecting

    public func connect(transport: any DevToolsTransport, screencast: BrowserGeometry.ScreencastSize) {
        disconnect()
        self.transport = transport
        self.screencast = screencast
        connection = .open
        lastError = nil
        transport.start(
            onMessage: { [weak self] data in MainActor.assumeIsolated { self?.receive(data) } },
            onClose: { [weak self] reason in MainActor.assumeIsolated { self?.transportClosed(reason) } })
        command("Target.setDiscoverTargets", ["discover": true])
    }

    public func disconnect() {
        guard let transport else { return }
        self.transport = nil
        transport.close()
        reset()
        connection = .closed
    }

    /// The socket ended without being asked to.
    public func transportClosed(_ reason: String) {
        guard transport != nil else { return }
        transport = nil
        reset()
        connection = .failed(reason)
    }

    /// A new frame size, when the pane changes.
    public func resize(screencast size: BrowserGeometry.ScreencastSize) {
        guard size != screencast else { return }
        screencast = size
        guard let session else { return }
        command("Page.stopScreencast", [:], session: session)
        startScreencast(session)
    }

    private func reset() {
        if let selected { wanted = selected }
        targets = []
        selected = nil
        frame = nil
        session = nil
        pending = [:]
    }

    // MARK: - Pages

    public func select(_ id: String) {
        guard transport != nil, id != selected || session == nil else { return }
        if let session {
            command("Page.stopScreencast", [:], session: session)
            command("Target.detachFromTarget", ["sessionId": session])
        }
        session = nil
        frame = nil
        selected = id
        command("Target.attachToTarget", ["targetId": id, "flatten": true]) { [weak self] result in
            guard let self else { return }
            guard let session = result["sessionId"] as? String else {
                self.lastError = "Target.attachToTarget answered without a session for page \(id)"
                return
            }
            // Another page was picked, or this one again, while this attach was answered.
            guard self.selected == id, self.session == nil else {
                self.command("Target.detachFromTarget", ["sessionId": session])
                return
            }
            self.session = session
            self.lastError = nil
            self.startScreencast(session)
        }
    }

    private func startScreencast(_ session: String) {
        command("Page.startScreencast", ["format": "jpeg", "quality": 80,
                                         "maxWidth": screencast.width, "maxHeight": screencast.height], session: session)
    }

    // MARK: - Messages from Chrome

    public func receive(_ data: Data) {
        let message: [String: Any]
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                lastError = "Chrome sent a message that is not a JSON object"
                return
            }
            message = object
        } catch {
            lastError = "Chrome sent a message that is not JSON — \(error.localizedDescription)"
            return
        }
        if let id = message["id"] as? Int {
            guard let request = pending.removeValue(forKey: id) else { return }
            if let error = message["error"] as? [String: Any] {
                lastError = "\(request.method) failed: \(error["message"] as? String ?? String(describing: error))"
            } else {
                request.onResult(message["result"] as? [String: Any] ?? [:])
            }
            return
        }
        let params = message["params"] as? [String: Any] ?? [:]
        switch message["method"] as? String {
        case "Target.targetCreated", "Target.targetInfoChanged":
            if let info = params["targetInfo"] as? [String: Any] { targetSeen(info) }
        case "Target.targetDestroyed":
            if let id = params["targetId"] as? String { targetGone(id) }
        case "Target.detachedFromTarget":
            if let gone = params["sessionId"] as? String, gone == session {
                session = nil
                frame = nil
            }
        case "Page.screencastFrame":
            screencastFrame(params, session: message["sessionId"] as? String)
        default:
            break
        }
    }

    private func targetSeen(_ info: [String: Any]) {
        guard info["type"] as? String == "page", let id = info["targetId"] as? String else { return }
        let title = info["title"] as? String ?? ""
        let url = info["url"] as? String ?? ""
        if let index = targets.firstIndex(where: { $0.id == id }) {
            targets[index].title = title
            targets[index].url = url
        } else {
            targets.append(Target(id: id, title: title, url: url))
            if selected == nil || (id == wanted && selected != wanted) { select(id) }
        }
    }

    private func targetGone(_ id: String) {
        targets.removeAll { $0.id == id }
        if wanted == id { wanted = nil }
        guard selected == id else { return }
        selected = nil
        session = nil
        frame = nil
        if let next = targets.first { select(next.id) }
    }

    /// Only the shown page's frames are drawn and acknowledged: one of a page detached since it was
    /// sent would be acknowledged on a session Chrome no longer has.
    private func screencastFrame(_ params: [String: Any], session frameSession: String?) {
        guard let frameSession, frameSession == session else { return }
        if let ack = params["sessionId"] as? Int {
            command("Page.screencastFrameAck", ["sessionId": ack], session: frameSession)
        }
        guard let text = params["data"] as? String, let jpeg = Data(base64Encoded: text) else {
            lastError = "Chrome sent a screencast frame that is not base64"
            return
        }
        let metadata = params["metadata"] as? [String: Any] ?? [:]
        let width = (metadata["deviceWidth"] as? NSNumber)?.doubleValue ?? 0
        let height = (metadata["deviceHeight"] as? NSNumber)?.doubleValue ?? 0
        frame = Frame(jpeg: jpeg, page: CGSize(width: width, height: height))
    }

    // MARK: - Taking over

    public func mouse(_ kind: MouseKind, at point: CGPoint, pane: CGSize, button: MouseButton, clicks: Int, modifiers: Int) {
        guard let session, let frame, let page = BrowserGeometry.pagePoint(point, pane: pane, page: frame.page) else { return }
        drove()
        command("Input.dispatchMouseEvent", ["type": kind.rawValue, "x": Double(page.x), "y": Double(page.y),
                                             "button": button.rawValue, "clickCount": clicks, "modifiers": modifiers],
                session: session)
    }

    public func wheel(at point: CGPoint, pane: CGSize, deltaX: Double, deltaY: Double) {
        guard let session, let frame, let page = BrowserGeometry.pagePoint(point, pane: pane, page: frame.page) else { return }
        drove()
        command("Input.dispatchMouseEvent", ["type": "mouseWheel", "x": Double(page.x), "y": Double(page.y),
                                             "deltaX": deltaX, "deltaY": deltaY], session: session)
    }

    public func key(_ kind: KeyKind, key: String, code: String, keyCode: Int, text: String?, modifiers: Int) {
        guard let session else { return }
        drove()
        var params: [String: Any] = ["type": kind.rawValue, "key": key, "code": code,
                                     "windowsVirtualKeyCode": keyCode, "modifiers": modifiers]
        if let text { params["text"] = text }
        command("Input.dispatchKeyEvent", params, session: session)
    }

    public func insertText(_ text: String) {
        guard let session else { return }
        drove()
        command("Input.insertText", ["text": text], session: session)
    }

    // MARK: - The bar

    public func navigate(to typed: String) {
        let address = Self.address(typed)
        guard let session, !address.isEmpty else { return }
        drove()
        command("Page.navigate", ["url": address], session: session) { [weak self] result in
            if let failure = result["errorText"] as? String, !failure.isEmpty {
                self?.lastError = "Could not open \(address): \(failure)"
            } else {
                self?.lastError = nil
            }
        }
    }

    public func reload() {
        guard let session else { return }
        drove()
        command("Page.reload", [:], session: session)
    }

    public func goBack() { stepHistory(by: -1) }
    public func goForward() { stepHistory(by: 1) }

    private func stepHistory(by step: Int) {
        guard let session else { return }
        drove()
        command("Page.getNavigationHistory", [:], session: session) { [weak self] result in
            guard let self, let current = result["currentIndex"] as? Int,
                  let entries = result["entries"] as? [[String: Any]] else { return }
            let index = current + step
            guard entries.indices.contains(index), let entry = entries[index]["id"] as? Int else { return }
            self.command("Page.navigateToHistoryEntry", ["entryId": entry], session: session)
        }
    }

    /// A typed address as a URL: `https://` unless it names its scheme, `http://` for this machine.
    static func address(_ typed: String) -> String {
        let text = typed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("://"), !text.hasPrefix("about:"), !text.hasPrefix("data:") else { return text }
        let local = ["localhost", "127.0.0.1", "[::1]", "0.0.0.0"].contains { text == $0 || text.hasPrefix($0 + ":") || text.hasPrefix($0 + "/") }
        return (local ? "http://" : "https://") + text
    }

    private func drove() {
        lastInput = now()
    }

    // MARK: - Sending

    private func command(_ method: String, _ params: [String: Any], session: String? = nil,
                         onResult: @escaping ([String: Any]) -> Void = { _ in }) {
        guard let transport else { return }
        let id = nextID
        nextID += 1
        var message: [String: Any] = ["id": id, "method": method, "params": params]
        if let session { message["sessionId"] = session }
        do {
            let data = try JSONSerialization.data(withJSONObject: message)
            pending[id] = (method, onResult)
            transport.send(data)
        } catch {
            lastError = "\(method) could not be sent — \(error.localizedDescription)"
        }
    }
}
