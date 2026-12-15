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
    /// Why each project's repository could not be found, until it is.
    private(set) var rootFailures: [String: String] = [:]
    /// Projects whose Browser was added from + before their repository was found: their tab shows
    /// meanwhile, and says why when the repository cannot be found.
    private(set) var adding: Set<String> = []
    /// Each repository root's Chrome, while its Browser is added.
    private(set) var status: [String: Status] = [:]
    private(set) var install: Install?
    /// The linkC sessions with a tab open in each repository's Chrome, as the last sweep saw them.
    private(set) var sessionsUsing: [String: Set<String>] = [:]

    @ObservationIgnored private var browser: SharedBrowser?
    @ObservationIgnored private var preferences: AppPreferences?
    /// Each project's repository lookup while it runs: a second caller waits for the same one.
    @ObservationIgnored private var resolving: [String: Task<String, any Error>] = [:]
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

    /// Whether `project`'s repository has its Browser added, or one was added before its repository was found.
    func isAdded(in project: String) -> Bool {
        if adding.contains(project) { return true }
        guard let root = roots[project], let preferences else { return false }
        return preferences.browserAdded(repository: root)
    }

    /// What `project`'s Browser pane shows.
    func shown(in project: String) -> BrowserState {
        let root = roots[project]
        let asked = root.map { preferences?.browserAdded(repository: $0) == true } ?? false
        return BrowserState.shown(root: root, status: root.flatMap { status[$0] }, rootFailure: rootFailures[project], asked: asked)
    }

    /// The root of `project`'s repository, once known.
    func root(of project: String) -> String? { roots[project] }

    /// A project came on screen: its repository is looked up once, and a Browser added earlier gets
    /// its Chrome back, or a `+ → Browser` that could not find the repository then finishes.
    func projectShown(_ project: String, onError: (String) -> Void) async {
        guard let root = await resolveRoot(of: project, onError: onError) else { return }
        await rootFound(project, root)
    }

    /// `+ → Browser`: marks the repository, starts its Chrome and returns its root; nil when the
    /// repository could not be found (the reason is on the hint bar and in the pane), or the tab was
    /// closed while it was looked up.
    func add(in project: String, onError: (String) -> Void) async -> String? {
        adding.insert(project)
        guard let root = await resolveRoot(of: project, onError: onError) else { return nil }
        await rootFound(project, root)
        return preferences?.browserAdded(repository: root) == true ? root : nil
    }

    /// The pane's `reconnect`: starts the repository's Chrome again, or looks for the repository again
    /// when it could not be found.
    func reconnect(in project: String, onError: (String) -> Void) async {
        if let root = roots[project] {
            await start(root)
        } else if adding.contains(project) {
            _ = await add(in: project, onError: onError)
        } else {
            await projectShown(project, onError: onError)
        }
    }

    /// Closing the Browser tab: stops Chrome, removes the browser file, clears the flag. A Browser added
    /// before its repository was found is only forgotten.
    func close(project: String) {
        adding.remove(project)
        guard let root = roots[project] else { return }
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

    /// `project`'s repository is known: finishes its add or starts its Chrome (`BrowserRootStep`). The add
    /// and `projectShown` both come here, so whichever finds the root first finishes the add, and the
    /// other does nothing.
    private func rootFound(_ project: String, _ root: String) async {
        switch BrowserRootStep.afterRootFound(
            adding: adding.contains(project), added: preferences?.browserAdded(repository: root) == true,
            hasState: status[root] != nil) {
        case .finishAdd:
            adding.remove(project)
            preferences?.setBrowserAdded(true, repository: root)
            await start(root)
        case .start:
            await start(root)
        case .nothing:
            break
        }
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

    /// The root of `project`'s repository: from the lookup already running, or a new one. When it fails
    /// the caller that began the lookup says why; one that waited on it does not say it twice.
    private func resolveRoot(of project: String, onError: (String) -> Void) async -> String? {
        if let known = roots[project] { return known }
        let lookup: Task<String, any Error>
        let began: Bool
        if let running = resolving[project] {
            lookup = running
            began = false
        } else {
            let git = self.git
            lookup = Task { try await SharedBrowser.repositoryRoot(of: project, runner: LiveProcessRunner(), git: git) }
            resolving[project] = lookup
            began = true
        }
        defer { if resolving[project] == lookup { resolving.removeValue(forKey: project) } }
        do {
            let root = try await lookup.value
            roots[project] = root
            rootFailures.removeValue(forKey: project)
            return root
        } catch {
            let reason = "linkC could not find the repository of \(project) — \(error.localizedDescription)"
            rootFailures[project] = reason
            if began { onError(reason) }
            return nil
        }
    }
}
