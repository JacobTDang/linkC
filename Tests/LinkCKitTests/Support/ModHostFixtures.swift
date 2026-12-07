import Foundation
import XCTest
@testable import LinkCKit

/// Mod folders on disk, a clock, and fakes for everything a `ModHost` is handed, so a test builds a
/// host the way the app does and drives it without a file watcher, a prompt or a screen.
@MainActor
final class ModHostHarness {
    /// A watcher a test fires by hand.
    final class FakeWatchers {
        struct Watch { let root: URL; let filter: ModWatchFilter; let onChange: @Sendable () -> Void }
        private(set) var started: [Watch] = []
        private(set) var stopped: [String] = []
        var failing: Set<String> = []

        func make(root: URL, filter: ModWatchFilter, onChange: @escaping @Sendable () -> Void) throws -> any ModFolderWatching {
            if failing.contains(root.path) { throw ModFailure(message: "no watching \(root.path)") }
            started.append(Watch(root: root, filter: filter, onChange: onChange))
            return Stop { [self] in stopped.append(root.path) }
        }

        /// Roots being watched now.
        var active: [String] { started.map(\.root.path).filter { !stopped.contains($0) } }

        /// A change somewhere the host cares about.
        func fire() { for watch in started where !stopped.contains(watch.root.path) { watch.onChange() } }

        /// A change at `path`: heard by the watchers whose filter says it matters.
        func fire(path: String) {
            for watch in started where !stopped.contains(watch.root.path) && watch.filter.isRelevant(path) { watch.onChange() }
        }

        private final class Stop: ModFolderWatching {
            let action: () -> Void
            init(_ action: @escaping () -> Void) { self.action = action }
            func stop() { action() }
        }
    }

    let root: URL
    let userMods: URL
    let storeDirectory: URL
    let projectA: String
    let projectB: String
    let defaults = InMemoryUserDefaults()
    let clock = ManualClock()
    /// What the host takes for the time now.
    private(set) var date = Date(timeIntervalSince1970: 1_800_000_000)
    let watchers = FakeWatchers()
    private(set) var toasts: [ModToast] = []
    private(set) var asked: [ModTrustRequest] = []
    /// What the host wrote to the log.
    private(set) var logged: [String] = []
    /// What the trust prompt answers.
    var trustAnswer = true

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-host-\(UUID().uuidString)")
        userMods = root.appendingPathComponent("user-mods")
        storeDirectory = root.appendingPathComponent("store")
        let a = root.appendingPathComponent("roblox-automation")
        let b = root.appendingPathComponent("other-repo")
        for folder in [userMods, a, b] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        projectA = ProjectPath.canonical(a.path)
        projectB = ProjectPath.canonical(b.path)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    /// `onToast` runs after a toast is recorded, with the host: for a test where showing a toast makes the
    /// app do something to the host.
    func makeHost(timeLimit: TimeInterval = 0.25, onToast: (@MainActor (ModHost, ModToast) -> Void)? = nil) throws -> ModHost {
        /// The host does not exist yet when its configuration is made.
        final class Box { var host: ModHost? }
        let box = Box()
        let made = try ModHost(configuration: .init(
            userModsDirectory: userMods,
            storeDirectory: storeDirectory,
            trust: ModTrustStore(defaults: defaults),
            transformer: ModTransformer.bundled(),
            clock: clock,
            now: { [unowned self] in date },
            log: { [unowned self] line in logged.append(line) },
            timeLimit: timeLimit,
            watch: { [watchers] root, filter, onChange in try watchers.make(root: root, filter: filter, onChange: onChange) },
            askTrust: { [unowned self] request in
                asked.append(request)
                return trustAnswer
            },
            toast: { [unowned self] toast in
                toasts.append(toast)
                if let onToast, let host = box.host { onToast(host, toast) }
            }))
        box.host = made
        return made
    }

    var toastTexts: [String] { toasts.map(\.text) }

    /// What mods themselves said with `$.toast`, without the "mod <name>: " the strip puts in front.
    var said: [String] {
        toasts.filter { $0.tone != .error }.compactMap { toast in
            toast.mod.map { String(toast.text.dropFirst("mod \($0): ".count)) }
        }
    }

    func advanceDate(by seconds: TimeInterval) { date.addTimeInterval(seconds) }

    /// `<project>/.linkc/mods`.
    func repoMods(_ project: String) -> URL {
        URL(fileURLWithPath: project).appendingPathComponent(".linkc/mods")
    }

    /// Writes a mod folder: `mod.json` (unless `manifest` is the raw text to put there), `index.ts`, and
    /// any other files by relative path.
    @discardableResult
    func writeMod(
        _ name: String, in directory: URL? = nil, version: String = "1.0.0", permissions: [String] = [],
        manifest: String? = nil, index: String, files: [String: String] = [:]
    ) throws -> URL {
        let folder = (directory ?? userMods).appendingPathComponent(name)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let json = manifest ?? """
        { "name": "\(name)", "version": "\(version)", "permissions": [\(permissions.map { "\"\($0)\"" }.joined(separator: ", "))] }
        """
        try Data(json.utf8).write(to: folder.appendingPathComponent("mod.json"))
        try Data(index.utf8).write(to: folder.appendingPathComponent("index.ts"))
        for (path, text) in files {
            let file = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }
        return folder
    }

    /// Waits for the host's debounce to start sleeping, lets it run out, then waits for the reload.
    func settleReload(_ host: ModHost, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<10_000 where clock.pendingSleeps.isEmpty { await Task.yield() }
        XCTAssertFalse(clock.pendingSleeps.isEmpty, "no reload was scheduled", file: file, line: line)
        clock.advance(by: .milliseconds(300))
        await host.pendingSync?.value
    }
}

/// Example mods, as the files a user would write.
enum ModFixtures {
    /// A user mod that toasts when a session waits for you: the mod the spec's example sounds would be.
    static let sessionToasts: (manifest: String, index: String) = (
        manifest: """
        { "name": "session-toasts", "version": "1.0.0", "description": "Toasts when a session waits for you",
          "permissions": ["events"] }
        """,
        index: """
        interface SessionSnapshot { id: string; agent: string; title: string; project: string; since: string }

        export function register($: LinkC): void {
          $.events.on("session.waiting", (session: SessionSnapshot) => {
            $.toast(`${session.agent} is waiting: ${session.title}`, "attention")
          })
        }
        """)
}
