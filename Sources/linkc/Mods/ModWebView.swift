import AppKit
import LinkCKit
import SwiftUI
@preconcurrency import WebKit

/// A mod's web page. It reads the published value here, so a publish updates this view and no other.
struct ModWebView: View {
    let content: ModWebContent

    var body: some View { ModWebPageView(content: content, json: content.page.json) }
}

/// A web tab has its own ephemeral store and scheme handler. Data only flows from its mod to the page.
private struct ModWebPageView: NSViewRepresentable {
    let content: ModWebContent
    /// Only here to make SwiftUI update the view when it changes: the coordinator reads the page itself.
    let json: String?

    func makeNSView(context: Context) -> ModWebFrame {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: "linkc-mod")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: URL(string: "linkc-mod://\(context.coordinator.host)/index.html")!))
        return ModWebFrame(view: view, page: context.coordinator)
    }

    func updateNSView(_ frame: ModWebFrame, context: Context) {
        context.coordinator.deliver(to: frame.view)
    }

    static func dismantleNSView(_ frame: ModWebFrame, coordinator: Coordinator) {
        let view = frame.view
        coordinator.delivery.loading()
        for task in coordinator.mediaTasks.values { task.cancel() }
        coordinator.mediaTasks.removeAll()
        view.stopLoading()
        view.navigationDelegate = nil
        view.loadHTMLString("", baseURL: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator(content: content) }

    final class Coordinator: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
        let files: [String: Data]
        let host: String
        let page: ModWebPage
        var mediaTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
        var delivery = ModWebDelivery()

        /// `webView` came on screen or left it: what was published meanwhile is sent when it is back.
        func setOnScreen(_ isOnScreen: Bool, _ webView: WKWebView) {
            guard delivery.isOnScreen != isOnScreen else { return }
            delivery.isOnScreen = isOnScreen
            deliver(to: webView)
        }

        init(content: ModWebContent) {
            files = content.files
            host = content.generation.uuidString.lowercased()
            page = content.page
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            delivery.loading()
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            delivery.loaded()
            deliver(to: webView)
        }

        func deliver(to webView: WKWebView) {
            guard let json = delivery.next(of: page) else { return }
            webView.callAsyncJavaScript("window.dispatchEvent(new CustomEvent('linkc:data', { detail: JSON.parse(json) }))",
                                        arguments: ["json": json], in: nil, in: .page) { result in
                if case .failure(let error) = result {
                    NSLog("linkC web data delivery failed: %@", String(describing: error))
                }
            }
        }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
            if let url = task.request.url, url.scheme == "linkc-mod", url.host == host,
               url.user == nil, url.password == nil, url.port == nil, url.query == nil,
               url.path.hasPrefix("/media/") {
                let token = String(url.path.dropFirst("/media/".count))
                guard let file = page.media[token] else { task.didFailWithError(URLError(.fileDoesNotExist)); return }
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
}

/// Where a page's web view sits in the window, telling the page when it can be seen: not while the window is hidden,
/// minimized or wholly covered.
private final class ModWebFrame: NSView {
    let view: WKWebView
    private let page: ModWebPageView.Coordinator

    init(view: WKWebView, page: ModWebPageView.Coordinator) {
        self.view = view
        self.page = page
        super.init(frame: .zero)
        view.frame = bounds
        view.autoresizingMask = [.width, .height]
        addSubview(view)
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
        page.setOnScreen(window?.occlusionState.contains(.visible) == true, view)
    }
}
