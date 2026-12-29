import AppKit
import LinkCKit
import WebKit

/// The process WebKit draws all of linkC's web pages in. Once macOS refuses its drawing (`GraphicsFreezes`) only a new
/// one helps: WebKit starts it by itself when the old one ends, and the pages stay loaded.
@MainActor
final class WebGraphics {
    static let shared = WebGraphics()

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private let views = NSHashTable<WKWebView>.weakObjects()
    private var freezes = GraphicsFreezes(existing: [])
    private var watcher: FolderWatcher?
    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Every web view linkC makes: WebKit names the process only through one.
    func add(_ view: WKWebView) { views.add(view) }

    /// Restarts the process after each freeze macOS reports from here on. `onRestart` is told how it went, and not
    /// called when no page was open.
    func watch(_ folder: URL = GraphicsFreezes.reports, onRestart: @escaping @MainActor (Result<Void, any Error>) -> Void) throws {
        watcher = try FolderWatcher(directory: folder) { [weak self] in
            let listing = Result { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
            Task { @MainActor in self?.reportsChanged(listing, onRestart: onRestart) }
        }
        freezes = GraphicsFreezes(existing: try FileManager.default.contentsOfDirectory(atPath: folder.path))
    }

    private func reportsChanged(_ listing: Result<[String], any Error>, onRestart: @escaping @MainActor (Result<Void, any Error>) -> Void) {
        let names: [String]
        do { names = try listing.get() } catch { return onRestart(.failure(error)) }
        guard let delay = freezes.restartDelay(listing: names, at: now) else { return }
        Task {
            try await Task.sleep(for: .seconds(delay))
            let result = Result { try restart() }
            freezes.restarted(at: now)
            switch result {
            case .success(true): onRestart(.success(()))
            case .success(false): break
            case .failure(let error): onRestart(.failure(error))
            }
        }
    }

    /// Ends the process. False when there is none: no page is open.
    @discardableResult
    func restart() throws -> Bool {
        guard let view = views.anyObject else { return false }
        // WebKit has no public name for it.
        let name = "_gpuProcessIdentifier"
        guard view.responds(to: NSSelectorFromString(name)), let pid = (view.value(forKey: name) as? NSNumber)?.int32Value else {
            throw Failure(errorDescription: "this macOS does not say which process draws web pages: restart linkC to get them back")
        }
        guard pid > 0 else { return false }
        guard kill(pid, SIGTERM) == 0 || errno == ESRCH else {
            throw Failure(errorDescription: "the process that draws web pages could not be ended: \(String(cString: strerror(errno)))")
        }
        NSLog("[linkC] web pages get a new graphics process (ended %d)", pid)
        return true
    }
}
