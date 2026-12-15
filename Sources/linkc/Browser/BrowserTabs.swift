import Foundation
import LinkCKit

/// The Browser tabs' state: each project's repository root, each repository's Chrome, and whether
/// agent-browser is installed. Writers are the actions below and `SharedBrowser.onChange`, never a view body.
@MainActor
@Observable
final class BrowserTabs {
    typealias Status = BrowserState

    /// Whether agent-browser is installed: nil until it has been looked for.
    enum Install: Equatable {
        case found(String)
        case missing(String)
    }

    /// Each canonical project path's repository root, once resolved.
    private(set) var roots: [String: String] = [:]
    /// Each repository root's Chrome, while its Browser is added.
    private(set) var status: [String: Status] = [:]
    private(set) var install: Install?
    /// The linkC sessions with a tab open in each repository's Chrome, as the last sweep saw them.
    private(set) var sessionsUsing: [String: Set<String>] = [:]

    @ObservationIgnored private var browser: SharedBrowser?
    @ObservationIgnored private var preferences: AppPreferences?
    @ObservationIgnored private var resolving: Set<String> = []
    @ObservationIgnored private let git = GitClient.resolveGit()

    func configure(browser: SharedBrowser?, preferences: AppPreferences) {
        self.browser = browser
        self.preferences = preferences
        browser?.onChange = { [weak self] root in self?.refresh(root) }
        // Begun here, before any start can be asked for: starts wait for it.
        browser?.pruneStaleFiles()
        Task { await locateAgentBrowser() }
    }

    func locateAgentBrowser() async {
        do {
            install = try await AgentBrowserInstall.locateOnLoginShell().map(Install.found)
                ?? .missing("agent-browser not found")
        } catch {
            install = .missing("agent-browser not found: \(error.localizedDescription)")
        }
    }

    /// Whether `project`'s repository has its Browser added.
    func isAdded(in project: String) -> Bool {
        guard let root = roots[project], let preferences else { return false }
        return preferences.browserAdded(repository: root)
    }

    /// The root of `project`'s repository, once known.
    func root(of project: String) -> String? { roots[project] }

    /// A project came on screen: its repository is looked up once, and a Browser added earlier gets
    /// its Chrome back.
    func projectShown(_ project: String, onError: (String) -> Void) async {
        guard let root = await resolveRoot(of: project, onError: onError) else { return }
        guard preferences?.browserAdded(repository: root) == true, status[root] == nil else { return }
        await start(root)
    }

    /// `+ → Browser`: marks the repository, starts its Chrome and returns its root; nil when the
    /// repository could not be found (the reason is on the hint bar).
    func add(in project: String, onError: (String) -> Void) async -> String? {
        guard let root = await resolveRoot(of: project, onError: onError) else { return nil }
        preferences?.setBrowserAdded(true, repository: root)
        await start(root)
        return root
    }

    /// Starts `root`'s Chrome again, for the pane's `reconnect`.
    func reconnect(_ root: String) async {
        await start(root)
    }

    /// Closing the Browser tab: stops Chrome, removes the browser file, clears the flag.
    func close(root: String) {
        preferences?.setBrowserAdded(false, repository: root)
        browser?.stop(repository: root)
        status.removeValue(forKey: root)
        sessionsUsing.removeValue(forKey: root)
    }

    func port(of root: String) -> Int? {
        if case .running(let port)? = status[root] { return port }
        return nil
    }

    /// The browser DevTools socket of the Chrome on `port`, through the one DevTools client linkC keeps.
    func browserSocket(port: Int) async throws -> URL {
        guard let browser else { throw LinkCError.process("linkC has no browser service") }
        return try await browser.browserSocket(port: port)
    }

    func owners(in root: String) -> [String: Set<String>] {
        browser?.owners(in: root) ?? [:]
    }

    private func start(_ root: String) async {
        guard let browser else {
            status[root] = .failed("linkC has no browser service")
            return
        }
        status[root] = .starting
        do {
            let port = try await browser.start(repository: root)
            if preferences?.browserAdded(repository: root) == true { status[root] = .running(port: port) }
        } catch {
            if preferences?.browserAdded(repository: root) == true { status[root] = .failed(error.localizedDescription) }
        }
    }

    /// Follows the browser's own changes: a Chrome that died, restarted or was left down.
    private func refresh(_ root: String) {
        guard preferences?.browserAdded(repository: root) == true, let browser else { return }
        // The flag is set, so linkC was asked to run it: with no state of its own, it is not running.
        status[root] = browser.state(of: root) ?? .failed("Google Chrome is not running for \(root).")
        sessionsUsing[root] = browser.sessionsUsing(root)
    }

    /// Called on the sweep, so the close question counts the agents using the browser now.
    func sampleSessions() {
        guard let browser else { return }
        for root in status.keys { sessionsUsing[root] = browser.sessionsUsing(root) }
    }

    private func resolveRoot(of project: String, onError: (String) -> Void) async -> String? {
        if let known = roots[project] { return known }
        guard resolving.insert(project).inserted else { return nil }
        defer { resolving.remove(project) }
        do {
            let root = try await SharedBrowser.repositoryRoot(of: project, runner: LiveProcessRunner(), git: git)
            roots[project] = root
            return root
        } catch {
            onError("linkC could not find the repository of \(project) — \(error.localizedDescription)")
            return nil
        }
    }
}
