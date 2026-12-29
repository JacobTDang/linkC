import AppKit
import LinkCKit
import SwiftUI
@preconcurrency import WebKit

/// A mod's web page. It reads the published value here, so a publish updates this view and no other.
struct ModWebView: View {
    let content: ModWebContent

    var body: some View { ModWebPageView(content: content, json: content.page.json) }

    /// Loads the content's pages anew, wherever they show.
    static func reload(_ content: ModWebContent) { ModWebPages.shared.reload(content.generation) }
}

/// Shows the page `ModWebPages` has for the content, and gives it back when the tab is left.
private struct ModWebPageView: NSViewRepresentable {
    let content: ModWebContent
    /// Only here to make SwiftUI update the view when it changes: the loaded page reads the value itself.
    let json: String?

    func makeNSView(context: Context) -> ModWebFrame { ModWebFrame(showing: ModWebPages.shared.page(for: content)) }

    func updateNSView(_ frame: ModWebFrame, context: Context) { frame.loaded.deliver() }

    static func dismantleNSView(_ frame: ModWebFrame, coordinator: ()) { ModWebPages.shared.leave(frame.loaded) }
}

/// The loaded pages that no tab shows just now. A new page costs a browser process and a load of its bundle, most of it
/// waited for, some of it on the main thread; a kept one has no window, so WebKit suspends its process, and comes back
/// as it was left. Memory is what it costs, so few are kept, not for long, and none once memory is short.
@MainActor
private final class ModWebPages {
    static let shared = ModWebPages()

    private var parking = ModWebParking<ModWebLoadedPage>(limit: 2, lifetime: 5 * 60)
    /// Every page there is, shown or kept.
    private let loaded = NSHashTable<ModWebLoadedPage>.weakObjects()
    private var expiry: Task<Void, Never>?
    private let memoryPressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    private init() {
        memoryPressure.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.close(self.parking.removeAll())
            }
        }
        memoryPressure.activate()
    }

    func page(for content: ModWebContent) -> ModWebLoadedPage {
        if let kept = parking.take(content.generation) {
            scheduleExpiry()
            return kept
        }
        content.page.onEnd = { [generation = content.generation] in ModWebPages.shared.end(generation) }
        let page = ModWebLoadedPage(content: content)
        loaded.add(page)
        return page
    }

    func reload(_ generation: UUID) {
        for page in loaded.allObjects where page.generation == generation { page.reload() }
    }

    func leave(_ loaded: ModWebLoadedPage) {
        guard loaded.page != nil, !loaded.isDead else { return loaded.close() }
        loaded.leaveWindow()
        close(parking.park(loaded, as: loaded.generation, at: now))
    }

    /// The mod's content is over, or its page died: a kept page goes at once.
    func end(_ generation: UUID) { close([parking.take(generation)].compactMap { $0 }) }

    private func close(_ pages: [ModWebLoadedPage]) {
        for page in pages { page.close() }
        scheduleExpiry()
    }

    private func scheduleExpiry() {
        expiry?.cancel()
        guard let next = parking.nextExpiry else { expiry = nil; return }
        expiry = Task { [weak self, wait = max(0, next - now)] in
            do { try await Task.sleep(for: .seconds(wait), clock: .suspending) } catch { return } // cancelled: set again
            guard let self else { return }
            self.close(self.parking.expire(at: self.now))
        }
    }
}

/// One loaded page: its web view, with an ephemeral store and scheme handler of its own. Data only flows from its mod
/// to the page.
@MainActor
private final class ModWebLoadedPage: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
    let generation: UUID
    /// Nil once the mod's content is over: only the host and the tab that shows it hold it.
    private(set) weak var page: ModWebPage?
    /// Nil once closed. The view holds this object as its scheme handler, so `close` must be called.
    private(set) var view: WKWebView?
    private let files: [String: Data]
    private let host: String
    private var mediaTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var delivery = ModWebDelivery()
    private var reloads = ModWebReloads()
    /// Its browser process died and it was not loaded again, so it shows nothing.
    private(set) var isDead = false

    init(content: ModWebContent) {
        generation = content.generation
        files = content.files
        host = content.generation.uuidString.lowercased()
        page = content.page
        super.init()
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.inactiveSchedulingPolicy = .suspend
        configuration.setURLSchemeHandler(self, forURLScheme: "linkc-mod")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        WebGraphics.shared.add(view)
        view.load(URLRequest(url: URL(string: "linkc-mod://\(host)/index.html")!))
        self.view = view
    }

    /// Its tab was left: nothing of it goes on playing, and with no window its process is suspended.
    func leaveWindow() {
        setOnScreen(false)
        view?.pauseAllMediaPlayback(completionHandler: nil)
        view?.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        view?.removeFromSuperview()
    }

    func enter(_ frame: NSView) {
        guard let view else { return }
        view.setAllMediaPlaybackSuspended(false, completionHandler: nil)
        view.frame = frame.bounds
        view.autoresizingMask = [.width, .height]
        frame.addSubview(view)
    }

    /// The user asked for it, so a page that was given up is tried again too.
    func reload() {
        isDead = false
        view?.reload()
    }

    func close() {
        for task in mediaTasks.values { task.cancel() }
        mediaTasks.removeAll()
        view?.stopLoading()
        view?.navigationDelegate = nil
        view?.removeFromSuperview()
        view = nil
    }

    /// The page came on screen or left it: what was published meanwhile is sent when it is back.
    func setOnScreen(_ isOnScreen: Bool) {
        guard delivery.isOnScreen != isOnScreen else { return }
        delivery.isOnScreen = isOnScreen
        deliver()
    }

    func deliver() {
        guard let view, let page, let json = delivery.next(of: page) else { return }
        view.callAsyncJavaScript("window.dispatchEvent(new CustomEvent('linkc:data', { detail: JSON.parse(json) }))",
                                 arguments: ["json": json], in: nil, in: .page) { result in
            if case .failure(let error) = result {
                NSLog("linkC web data delivery failed: %@", String(describing: error))
            }
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        delivery.loading()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        delivery.loaded()
        deliver()
    }

    /// The system ends browser processes when memory is short, and those with no window first. A shown page is loaded
    /// again; a kept one is dropped, and its tab loads a new one.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        delivery.loading()
        guard webView.superview != nil else { return ModWebPages.shared.end(generation) }
        guard reloads.mayReload(at: ProcessInfo.processInfo.systemUptime) else {
            isDead = true
            NSLog("linkC web page keeps ending its browser process: not loaded again until its tab is opened again")
            return
        }
        webView.reload()
    }

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        if let url = task.request.url, url.scheme == "linkc-mod", url.host == host,
           url.user == nil, url.password == nil, url.port == nil, url.query == nil,
           url.path.hasPrefix("/media/") {
            let token = String(url.path.dropFirst("/media/".count))
            guard let file = page?.media[token] else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
            serve(file, to: task, url: url)
            return
        }
        guard let url = task.request.url, url.scheme == "linkc-mod", url.host == host,
              url.user == nil, url.password == nil, url.port == nil,
              let path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath.removingPercentEncoding,
              path.hasPrefix("/"), !path.contains("\\"),
              path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
                .allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              let bytes = files["web" + path] else {
            task.didFailWithError(URLError(.fileDoesNotExist))
            return
        }
        let ext = url.pathExtension.lowercased()
        let mime: String
        switch ext {
        case "html": mime = "text/html"
        case "js", "mjs": mime = "text/javascript"
        case "css": mime = "text/css"
        case "json": mime = "application/json"
        case "svg": mime = "image/svg+xml"
        case "png": mime = "image/png"
        case "jpg", "jpeg": mime = "image/jpeg"
        case "gif": mime = "image/gif"
        case "webp": mime = "image/webp"
        case "woff": mime = "font/woff"
        case "woff2": mime = "font/woff2"
        default: mime = "application/octet-stream"
        }
        let headers = ["Content-Type": mime, "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; media-src 'self'; font-src 'self' data:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"]
        guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
            task.didFailWithError(URLError(.badServerResponse)); return
        }
        task.didReceive(response)
        task.didReceive(bytes)
        task.didFinish()
    }

    func serve(_ file: ModWebMedia, to schemeTask: any WKURLSchemeTask, url: URL) {
        let key = ObjectIdentifier(schemeTask as AnyObject)
        let requestRange = schemeTask.request.value(forHTTPHeaderField: "Range")
        mediaTasks[key] = Task { @MainActor [weak self] in
            defer { self?.mediaTasks[key] = nil }
            do {
                let version = try await Task.detached { try file.version() }.value
                let size = version.size
                guard !Task.isCancelled else { return }
                let range = WebMediaRange.parse(header: requestRange, size: size)
                var headers = ["Content-Type": file.mime, "Accept-Ranges": "bytes", "Cache-Control": "no-store"]
                let start: Int, end: Int, status: Int
                switch range {
                case .full: start = 0; end = size - 1; status = 200
                case .partial(let first, let last):
                    start = first; end = last; status = 206
                    headers["Content-Range"] = "bytes \(first)-\(last)/\(size)"
                case .unsatisfiable:
                    headers["Content-Range"] = "bytes */\(size)"
                    guard let response = HTTPURLResponse(url: url, statusCode: 416, httpVersion: "HTTP/1.1", headerFields: headers) else { throw URLError(.badServerResponse) }
                    schemeTask.didReceive(response); schemeTask.didFinish(); return
                }
                headers["Content-Length"] = String(max(0, end - start + 1))
                guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers) else { throw URLError(.badServerResponse) }
                schemeTask.didReceive(response)
                var offset = start
                while offset <= end {
                    let length = min(1024 * 1024, end - offset + 1)
                    let position = offset
                    let bytes = try await Task.detached { try file.chunk(offset: position, count: length, expected: version) }.value
                    guard !Task.isCancelled else { return }
                    guard !bytes.isEmpty else { throw URLError(.cannotDecodeContentData) }
                    schemeTask.didReceive(bytes)
                    offset += bytes.count
                }
                if !Task.isCancelled { schemeTask.didFinish() }
            } catch {
                if !Task.isCancelled { schemeTask.didFailWithError(error) }
            }
        }
    }

    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {
        mediaTasks.removeValue(forKey: ObjectIdentifier(task as AnyObject))?.cancel()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        // Only the initial document (and its fragments) may be navigated to. No popups or remote pages.
        let url = action.request.url
        let allowed = action.targetFrame?.isMainFrame == true && url?.scheme == "linkc-mod"
            && url?.host == host && url?.path == "/index.html" && url?.query == nil
        decisionHandler(allowed ? .allow : .cancel)
    }
}

/// Where a page sits in the window, telling it when it can be seen: not while the window is hidden, minimized or
/// wholly covered.
private final class ModWebFrame: NSView {
    let loaded: ModWebLoadedPage

    init(showing loaded: ModWebLoadedPage) {
        self.loaded = loaded
        super.init(frame: .zero)
        loaded.enter(self)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        let center = NotificationCenter.default, changed = NSWindow.didChangeOcclusionStateNotification
        if let window { center.removeObserver(self, name: changed, object: window) }
        if let newWindow { center.addObserver(self, selector: #selector(visibilityChanged), name: changed, object: newWindow) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        visibilityChanged()
    }

    @objc private func visibilityChanged() {
        // Once this tab was left the page may be in another frame already, which speaks for it.
        guard loaded.view?.superview === self else { return }
        loaded.setOnScreen(window?.occlusionState.contains(.visible) == true)
    }
}
