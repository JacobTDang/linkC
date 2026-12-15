import AppKit
import LinkCKit

/// ⌥Q dictation. The controller is built at start-up, once there are terminals to type into.
extension AppModel {
    /// The terminal dictated words go to: the one in the key torn-off window, else the selected one while it is
    /// what the panel shows, with no screen, Board, app tab or subagent reader over it. nil when nothing
    /// is showing a terminal.
    var dictationTargetId: String? {
        if let id = keyWindowSessionId { return id }
        guard boardProject == nil, appTab == nil, modTab == nil, browserProject == nil, readingAgent == nil else { return nil }
        return onScreenSessionId
    }

    /// Builds the dictation controller and starts listening for its keys.
    func startDictation() {
        let controller = DictationController(
            engine: SpeechDictationEngine(),
            sink: TerminalDictationSink(model: self),
            surface: { [weak self] message in self?.surface(error: message) },
            hasKeyWindow: { await Self.keyWindowSoon() })
        dictation = controller
        dictationKey.start(for: controller)
    }

    /// Whether linkC has a key window, waiting up to `timeout` for one that is on its way: the system's permission
    /// prompt takes the keyboard, and gives it back a moment after it closes.
    private static func keyWindowSoon(within timeout: Duration = .milliseconds(500)) async -> Bool {
        if NSApp.keyWindow == nil { await KeyWindowWait().wait(for: timeout) }
        return NSApp.keyWindow != nil
    }
}

/// Waits for any window of linkC to become key, or for a time limit, whichever comes first.
@MainActor
private final class KeyWindowWait {
    private var continuation: CheckedContinuation<Void, Never>?
    private var observer: (any NSObjectProtocol)?
    private var limit: Task<Void, Never>?

    func wait(for timeout: Duration) async {
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            observer = NotificationCenter.default.addObserver(
                forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
            ) { @Sendable [weak self] _ in
                MainActor.assumeIsolated { self?.done() }
            }
            limit = Task { [weak self] in
                do {
                    try await Task.sleep(for: timeout)
                } catch {
                    return // a window became key first, and this was cancelled
                }
                self?.done()
            }
        }
    }

    private func done() {
        continuation?.resume()
        continuation = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        limit?.cancel()
        limit = nil
    }
}
