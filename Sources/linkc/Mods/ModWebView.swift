import AppKit
import LinkCKit
import SwiftUI
@preconcurrency import WebKit

/// A web tab has its own ephemeral store, process pool and scheme handler. It receives no native bridge.
struct ModWebView: NSViewRepresentable {
    let content: ModWebContent

    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.setURLSchemeHandler(context.coordinator, forURLScheme: "linkc-mod")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: URL(string: "linkc-mod://\(context.coordinator.host)/index.html")!))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.stopLoading()
        view.navigationDelegate = nil
        view.loadHTMLString("", baseURL: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator(files: content.files, host: content.generation.uuidString.lowercased()) }

    final class Coordinator: NSObject, WKURLSchemeHandler, WKNavigationDelegate {
        let files: [String: Data]
        let host: String
        init(files: [String: Data], host: String) { self.files = files; self.host = host }

        func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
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
            let headers = ["Content-Type": mime, "Content-Security-Policy": "default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self' data:; connect-src 'none'; frame-src 'none'; object-src 'none'; base-uri 'none'; form-action 'none'"]
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers) else {
                task.didFailWithError(URLError(.badServerResponse)); return
            }
            task.didReceive(response)
            task.didReceive(bytes)
            task.didFinish()
        }

        func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) {}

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
