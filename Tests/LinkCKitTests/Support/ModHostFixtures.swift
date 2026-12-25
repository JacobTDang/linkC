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
    /// Where agents' posts go and where the host lists its mods: never the real Application Support.
    let posts: ModPostLocation
    let projectA: String
    let projectB: String
    let defaults = InMemoryUserDefaults()
    let clock = ManualClock()
    /// What the host takes for the monotonic time now, in seconds.
    private(set) var uptime: TimeInterval = 5_000
    let watchers = FakeWatchers()
    private(set) var toasts: [ModToast] = []
    private(set) var asked: [ModTrustRequest] = []
    /// What the host wrote to the log.
    private(set) var logged: [String] = []
    /// What `$.session.list()` reads: every session linkC has.
    var sessions: [ModSessionSnapshot] = []
    /// Runs as linkC is asked for the sessions, before it answers: a moment in the middle of a mod's call.
    var onSessions: (() -> Void)?
    /// What mods sent with `$.session.send`, as linkC was asked to deliver it.
    private(set) var sent: [(session: String, text: String, mod: ModID)] = []
    /// Why delivering a message fails, when it does.
    var sendFailure: ModFailure?
    /// What mods played with `$.sound`, as the host asked linkC to play it, and for which mod.
    private(set) var plays: [(sound: String, mod: ModID)] = []
    /// The names of the sounds that were played.
    var played: [String] { plays.map(\.sound) }
    /// What `$.open` opens with: it records what it was asked to open, and with which app.
    let workspace = FakeModWorkspace()
    /// What mods opened with `$.open`, and the app each was opened with.
    var opened: [FakeModWorkspace.Opened] { workspace.opened }
    /// The network `$.http.fetch` reaches: none, unless a test gives one.
    var http: any ModHTTPTransport = NoNetwork()
    /// What starts the programs `$.exec` runs: nothing, unless a test gives a launcher.
    var launcher: any ModProcessLauncher = NoPrograms()
    /// The login shell's `PATH`, as linkC would read it; a throw is a shell that cannot say.
    var loginPath: @Sendable () async throws -> String = { "/usr/bin:/bin" }
    /// How many times linkC asked the login shell for its `PATH`.
    var loginPathReads: Int { pathReads.count }
    private let pathReads = PathReads()
    var connectorLimits = ModConnectorLimits()
    /// What the trust prompt answers.
    var trustAnswer = true
    /// Runs while the trust prompt is open: for a test where the files change under the question.
    var whileAsking: (() -> Void)?

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("linkc-mod-host-\(UUID().uuidString)")
        userMods = root.appendingPathComponent("user-mods")
        storeDirectory = root.appendingPathComponent("store")
        posts = ModPostLocation(root: root.appendingPathComponent("mod-posts"))
        let a = root.appendingPathComponent("roblox-automation")
        let b = root.appendingPathComponent("other-repo")
        for folder in [userMods, a, b] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        projectA = ProjectPath.canonical(a.path)
        projectB = ProjectPath.canonical(b.path)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }

    /// `onToast` runs after a toast is recorded, with the host: for a test where showing a toast makes the
    /// app do something to the host.
    func makeHost(timeLimit: TimeInterval = 0.25, onToast: (@MainActor (ModHost, ModToast) -> Void)? = nil,
                  configure: (inout ModHost.Configuration) -> Void = { _ in }) throws -> ModHost {
        /// The host does not exist yet when its configuration is made.
        final class Box { var host: ModHost? }
        let box = Box()
        var configuration = ModHost.Configuration(
            userModsDirectory: userMods,
            storeDirectory: storeDirectory,
            posts: posts,
            trust: ModTrustStore(defaults: defaults),
            transformer: try ModTransformer.bundled(),
            clock: clock,
            uptime: { [unowned self] in uptime },
            log: { [unowned self] line in logged.append(line) },
            timeLimit: timeLimit,
            watch: { [watchers] root, filter, onChange in try watchers.make(root: root, filter: filter, onChange: onChange) },
            sessions: { [unowned self] in
                onSessions?()
                return sessions
            },
            sendToSession: { [unowned self] session, text, mod in
                if let sendFailure { throw sendFailure }
                sent.append((session, text, mod))
            },
            askTrust: { [unowned self] request in
                asked.append(request)
                whileAsking?()
                return trustAnswer
            },
            toast: { [unowned self] toast in
                toasts.append(toast)
                if let onToast, let host = box.host { onToast(host, toast) }
            },
            playSound: { [unowned self] name, mod in plays.append((name, mod)) })
        configuration.connectors = ModConnectors(
            workspace: workspace,
            http: http, exec: launcher,
            loginPath: { [loginPath, pathReads] in
                pathReads.add()
                return try await loginPath()
            },
            limits: connectorLimits)
        configure(&configuration)
        let made = try ModHost(configuration: configuration)
        box.host = made
        return made
    }

    /// A network that refuses every request: a test that fetches gives the harness a transport of its own.
    struct NoNetwork: ModHTTPTransport {
        func send(_ request: ModHTTPRequest, limits: ModConnectorLimits, allowRedirect: @escaping @Sendable (URL) -> Bool) async throws -> ModHTTPResponse {
            throw ModFailure(message: "no network in this test")
        }
    }

    /// A launcher that starts nothing: a test that runs programs gives the harness a launcher of its own.
    struct NoPrograms: ModProcessLauncher {
        func run(_ executable: String, arguments: [String], in folder: URL, path: String?, limits: ModConnectorLimits) async throws -> ModExecResult {
            throw ModFailure(message: "no programs in this test")
        }
    }

    private final class PathReads: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        var count: Int { lock.withLock { value } }
        func add() { lock.withLock { value += 1 } }
    }

    private let postTicks = PostTicks()

    private final class PostTicks: @unchecked Sendable {
        var time = Date(timeIntervalSince1970: 1_800_000_000)
        var count = 0
    }

    /// Posts as `linkc-mcp` writes them: the same writer, with a clock that moves a millisecond each time.
    var postWriter: ModPostWriter {
        ModPostWriter(
            location: posts,
            now: { [postTicks] in
                postTicks.time = postTicks.time.addingTimeInterval(0.001)
                return postTicks.time
            },
            suffix: { [postTicks] in
                postTicks.count += 1
                return String(format: "%04x", postTicks.count)
            })
    }

    /// Where a post to `mod` is written.
    func postFolder(_ mod: ModID) -> URL { posts.folder(for: mod) }

    /// A change in `mod`'s post folder, as the file watcher reports it.
    func firePosts(_ mod: ModID) {
        watchers.fire(path: postFolder(mod).path + "/new.json")
    }

    /// Lets the host's tasks run until `condition` holds (or says it never did).
    func settle(_ message: String = "the host never got there", file: StaticString = #filePath, line: UInt = #line,
                until condition: () -> Bool) async {
        // By the clock, not by a number of tries: the mods run on threads of their own.
        let deadline = Date().addingTimeInterval(20)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(1)) }
        XCTAssertTrue(condition(), message, file: file, line: line)
    }

    /// Lets the host take in what was fired and its mods do all of it, for a test that waits for something not to
    /// happen.
    func letTasksRun(_ host: ModHost) async {
        for _ in 0..<300 { await Task.yield() }
        await host.idle()
    }

    /// Forgets what was said, for a test that runs several mods one after another.
    func cleanSurfaces() {
        toasts = []
        try? FileManager.default.removeItem(at: repoMods(projectA))
    }

    var toastTexts: [String] { toasts.map(\.text) }

    /// What mods themselves said with `$.toast`, without the "mod <name>: " the strip puts in front.
    var said: [String] {
        toasts.filter { $0.tone != .error }.compactMap { toast in
            toast.mod.map { String(toast.text.dropFirst("mod \($0): ".count)) }
        }
    }

    func advanceUptime(by seconds: TimeInterval) { uptime += seconds }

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
    /// A repo mod like the roblox-automation progress tab, drawn from what agents post to it: a meter and the
    /// newest picture, redrawn on each post.
    static let postedProgress: (manifest: String, index: String) = (
        manifest: """
        { "name": "progress", "version": "1.0.0", "description": "Progress of the retest run, as the agent reports it",
          "permissions": ["tab", "data"] }
        """,
        index: """
        interface Post { data: { step: string; pct: number }; image?: string }

        let current: Post | null = null

        export function register($: LinkC): void {
          current = $.data.latest()
          $.data.on((post: Post) => { current = post; $.ui.refresh() })
          $.tab.add("run", "Run", () => {
            if (!current) return [$.ui.Text({ text: "waiting for the agent", tone: "tertiary" })]
            const rows = [
              $.ui.Text({ text: current.data.step, bold: true }),
              $.ui.Meter({ label: "run", value: current.data.pct, detail: Math.round(current.data.pct * 100) + "%" }),
            ]
            return current.image ? [...rows, $.ui.Image({ path: current.image, maxHeight: 12 })] : rows
          })
        }
        """)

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

    /// A repo mod like the roblox-automation progress tab: a tab, an inspector section, a sidebar block and a
    /// bar widget, all drawn from one state that a button changes.
    static let progress: (manifest: String, index: String) = (
        manifest: """
        { "name": "progress", "version": "1.0.0", "description": "Progress of the retest run",
          "permissions": ["tab", "inspector", "sidebar", "bar", "fs:read"] }
        """,
        index: """
        let step = 2

        function steps($: LinkC) {
          return [1, 2, 3, 4, 5].map((n) => ({
            glyph: n < step ? "●" : n === step ? "◉" : "○",
            title: "step " + n,
            detail: n === step ? "now" : undefined,
            onClick: () => { step = n; $.ui.refresh() },
          }))
        }

        export function register($: LinkC): void {
          $.tab.add("overview", "Progress", () => [
            $.ui.Text({ text: "retest boo-louder", tone: "primary", bold: true }),
            $.ui.Meter({ label: "run", value: step / 5, detail: step + "/5" }),
            $.ui.List({ items: steps($) }),
            $.ui.Divider(),
            $.ui.Row({ children: [
              $.ui.Button({ title: "next", onClick: () => { step = Math.min(5, step + 1); $.ui.refresh() } }),
              $.ui.Text({ text: "updated by agents", tone: "tertiary" }),
            ] }),
            $.ui.Markdown({ text: "**note** the sheet is in `progress/`" }),
          ])
          $.inspector.section("run", "Run", () => [$.ui.Meter({ label: "run", value: step / 5 })])
          $.sidebar.section("run", "Run", () => [$.ui.Text({ text: "step " + step + " of 5", tone: "secondary" })])
          $.bar.widget("run", () => [$.ui.Text({ text: "run " + step + "/5", tone: "attention" })])
        }
        """)
}

/// The macOS workspace as a test sets it up: apps by bundle id, the app that opens each kind of target, and
/// what was opened with which app.
@MainActor
final class FakeModWorkspace: ModWorkspace {
    struct Opened: Equatable {
        let url: URL?
        let app: URL
    }

    static let browser = URL(fileURLWithPath: "/Applications/Browser.app")
    static let textEdit = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
    static let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
    static let calendar = URL(fileURLWithPath: "/System/Applications/Calendar.app")

    var apps: [String: URL] = ["com.apple.iCal": calendar]
    /// The app that opens a target, by its URL, when not the usual one.
    var handlers: [URL: URL] = [:]
    /// Folders macOS shows as one file.
    var packages: Set<String> = []
    /// Why opening fails, when it does.
    var failure: ModFailure?
    private(set) var opened: [Opened] = []

    func isPackage(_ url: URL) -> Bool { packages.contains(url.path) }

    func app(bundleID: String) -> URL? { apps[bundleID] }

    func handler(for url: URL) -> URL? {
        if let app = handlers[url] { return app }
        if !url.isFileURL { return Self.browser }
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &folder) && folder.boolValue ? Self.finder : Self.textEdit
    }

    func open(_ url: URL?, with app: URL) throws {
        if let failure { throw failure }
        opened.append(Opened(url: url, app: app))
    }
}

extension ModHost {
    /// Posts `event` and waits until the mods are done with it, and with whatever they asked for because of it.
    func deliver(_ event: ModEvent) async {
        post(event)
        await idle()
    }
}
