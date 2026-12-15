import AppKit
import LinkCKit

/// The macOS workspace, as `$.open` reaches it. LinkCKit checks every target and the app that will open it;
/// this only finds apps and opens with the one it was handed. A failure macOS reports after the call returned
/// goes to `report`, naming the mod's target.
@MainActor
struct AppModWorkspace: ModWorkspace {
    let report: @MainActor (String) -> Void

    func isPackage(_ url: URL) -> Bool { NSWorkspace.shared.isFilePackage(atPath: url.path) }

    func app(bundleID: String) -> URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) }

    func handler(for url: URL) -> URL? { NSWorkspace.shared.urlForApplication(toOpen: url) }

    func open(_ url: URL?, with app: URL) throws {
        let what = url.map { $0.isFileURL ? $0.path : $0.absoluteString } ?? app.path
        let report = self.report
        let done: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { _, error in
            guard let error else { return }
            let message = "a mod's $.open of \(what) failed: \(error.localizedDescription)"
            Task { @MainActor in report(message) }
        }
        let configuration = NSWorkspace.OpenConfiguration()
        if let url {
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: configuration, completionHandler: done)
        } else {
            NSWorkspace.shared.openApplication(at: app, configuration: configuration, completionHandler: done)
        }
    }
}
