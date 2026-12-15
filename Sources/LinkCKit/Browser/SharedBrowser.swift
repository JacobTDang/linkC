import CryptoKit
import Darwin
import Foundation

/// Runs one headless Chrome per repository the user added a browser to, and keeps its browser file
/// (`BrowserFiles`) while it answers: every agent's `linkc-browser` server finds it there. Notes which
/// linkC session each tab belongs to, and closes a session's tabs when it ends.
///
/// Every wait (for Chrome's port, for a closed tab) is an `await`; nothing here blocks the main thread.
@MainActor
public final class SharedBrowser {
    public static let chromePath = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
    /// How long a new Chrome has to publish its DevTools port.
    nonisolated static let portTimeout: TimeInterval = 5
    /// How soon after a restart a Chrome that dies again is left down.
    static let retryDelay: TimeInterval = 60
    /// How long a start waits for the repository's own Chrome that was told to stop, before killing it.
    nonisolated static let stopTimeout: TimeInterval = 5

    /// The agent-browser session a linkC session's `linkc-browser` server attaches as.
    public nonisolated static func sessionName(for sessionId: String) -> String {
        "linkc-\(sessionId)"
    }

    /// The linkC session an agent-browser session name stands for; nil for a name linkC did not make
    /// from one (`linkc-<pid>` from an agent with no linkC session is read as that pid, which no
    /// session has).
    public nonisolated static func sessionId(fromSessionName name: String) -> String? {
        guard name.hasPrefix("linkc-"), name.count > "linkc-".count else { return nil }
        return String(name.dropFirst("linkc-".count))
    }

    private struct Running: Sendable {
        let id: UUID
        let process: any SharedBrowserProcess
        let port: Int
        /// Every page target seen so far, so a new one can be told from an old one.
        var known: Set<String>
        /// Chrome's only page target at launch, until it is closed or the close is attempted.
        var initialBlank: String?
        /// The sessions each tab may belong to; it is closed when the last of them ends. Chrome's
        /// own first tab has none.
        var owners: [String: Set<String>] = [:]
        /// The sessions seen using this Chrome: pinned to one of its tabs, or owning one.
        var attached: Set<String> = []

        /// Updates `owners` from one look at the browser. A tab a session is pinned to is that
        /// session's alone. A new tab belongs to the owners of the tab that opened it, and
        /// otherwise to every session attached now, as any of them may have opened it: one
        /// pinned and left between two looks is never seen pinned, and agent-browser's
        /// `Target.createTarget` leaves no opener.
        mutating func track(_ pages: [PageTarget], pins: [String: String]) {
            let open = Set(pages.map(\.id))
            owners = owners.filter { open.contains($0.key) }
            for (session, target) in pins where open.contains(target) {
                owners[target] = [session]
                attached.insert(session)
            }
            var fresh = pages.filter { !known.contains($0.id) && owners[$0.id] == nil }
            var found = true
            while found {
                found = false
                for page in fresh {
                    guard let opener = page.opener, let by = owners[opener] else { continue }
                    owners[page.id] = by
                    found = true
                }
                fresh.removeAll { owners[$0.id] != nil }
            }
            if !attached.isEmpty {
                for page in fresh { owners[page.id] = attached }
            }
            known = open
        }

        /// Gives up `session`'s claims on the tabs and returns the tabs nobody else may own.
        mutating func release(_ session: String) -> [String] {
            attached.remove(session)
            var orphaned: [String] = []
            for (tab, claims) in owners where claims.contains(session) {
                let rest = claims.intersection(attached)
                if rest.isEmpty {
                    orphaned.append(tab)
                    owners.removeValue(forKey: tab)
                } else {
                    owners[tab] = rest
                }
            }
            return orphaned.sorted()
        }
    }

    private enum Instance {
        case starting(Task<Result<Running, StartFailure>, Never>)
        case running(Running)
    }

    private let applicationSupport: URL
    private let agentBrowserHome: URL
    private let files: BrowserFiles
    private let chromePath: String
    private let launcher: any SharedBrowserLaunching
    private let devTools: any SharedBrowserDevTools
    private let processes: any SharedBrowserProcessInspecting
    private let now: () -> Date
    private let sleep: (TimeInterval) async throws -> Void
    private let report: (String) -> Void

    private var instances: [String: Instance] = [:]
    /// Chromes told to stop that had not exited then, per repository. One still running holds the
    /// profile's lock, so the repository's next start waits for it.
    private var stopping: [String: [UUID: any SharedBrowserProcess]] = [:]
    /// The Chrome each starting repository launched, until its start ends: quitting stops it.
    private var launching: [String: any SharedBrowserProcess] = [:]
    /// When each repository's Chrome was last started again after it died.
    private var restarts: [String: Date] = [:]
    /// Why each repository's Chrome is down, when it went down by itself or could not start.
    private var failures: [String: String] = [:]
    private var reportedKinds: Set<String> = []
    private var cleanups: [UUID: Task<Void, Never>] = [:]
    private var tracking = false
    /// The launch-time prune while it runs: starts wait for it, so it never removes a file they wrote.
    private var pruning: Task<Void, Never>?
    /// How many times each repository was stopped. A start that waited for the prune has no instance
    /// for `stop` to cancel, so it compares this with what it saw when it was asked.
    private var stops: [String: Int] = [:]
    /// Set by `stopAll` at quit: a start still waiting for the prune then launches nothing, since nothing
    /// may run after linkC quits.
    private var quitting = false

    /// Runs whenever a repository's Chrome starts, stops or dies, with its root.
    public var onChange: (String) -> Void = { _ in }

    public init(
        applicationSupport: URL,
        agentBrowserHome: URL,
        files: BrowserFiles,
        chromePath: String = SharedBrowser.chromePath,
        launcher: any SharedBrowserLaunching = LiveSharedBrowserLauncher(),
        devTools: any SharedBrowserDevTools = LiveSharedBrowserDevTools(),
        processes: any SharedBrowserProcessInspecting = LiveSharedBrowserProcesses(),
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) },
        report: @escaping (String) -> Void
    ) {
        self.applicationSupport = applicationSupport
        self.agentBrowserHome = agentBrowserHome
        self.files = files
        self.chromePath = chromePath
        self.launcher = launcher
        self.devTools = devTools
        self.processes = processes
        self.now = now
        self.sleep = sleep
        self.report = report
    }

    // MARK: - Repositories

    /// Starts `root`'s Chrome, or waits for the one starting, and returns its DevTools port once its
    /// browser file is written. Throws, saying why, when Chrome cannot start or the file cannot be
    /// written; nothing is left running then.
    public func start(repository root: String) async throws -> Int {
        let stopsAtAsk = stops[root, default: 0]
        if let pruning { await pruning.value }
        guard !quitting else {
            throw LinkCError.process(StartFailure.quitting.message(project: root))
        }
        guard stops[root, default: 0] == stopsAtAsk else {
            throw LinkCError.process(StartFailure.stoppedWhileStarting.message(project: root))
        }
        if case .running(let running)? = instances[root] {
            if running.process.isRunning { return running.port }
            chromeExited(repository: root, id: running.id, status: nil)
        }
        let task: Task<Result<Running, StartFailure>, Never>
        if case .starting(let starting)? = instances[root] {
            task = starting
        } else {
            task = Task { await self.launch(repository: root) }
            instances[root] = .starting(task)
            failures.removeValue(forKey: root)
            onChange(root)
        }
        switch await task.value {
        case .success(let running): return running.port
        case .failure(let failure): throw LinkCError.process(failure.message(project: root))
        }
    }

    /// Stops `root`'s Chrome and removes its browser file. A Chrome still starting is stopped too.
    public func stop(repository root: String) {
        stops[root, default: 0] += 1
        switch instances.removeValue(forKey: root) {
        case .running(let running)?: stop(running.process, id: running.id, project: root)
        case .starting(let task)?: task.cancel()
        case nil: break
        }
        launching.removeValue(forKey: root).map { stop($0, id: UUID(), project: root) }
        failures.removeValue(forKey: root)
        removeBrowserFile(of: root)
        onChange(root)
    }

    /// What `root`'s Chrome is doing: starting, running, or down and why. nil when linkC was never asked
    /// to start it, or was asked to stop it.
    public func state(of root: String) -> BrowserState? {
        switch instances[root] {
        case .running(let running)?: return .running(port: running.port)
        case .starting?: return .starting
        case nil: return failures[root].map(BrowserState.failed)
        }
    }

    /// The port of `root`'s running Chrome; nil while it is not running.
    public func port(of root: String) -> Int? {
        guard case .running(let running)? = instances[root] else { return nil }
        return running.port
    }

    /// The browser DevTools socket of the Chrome on `port`, through this browser's one DevTools client.
    public func browserSocket(port: Int) async throws -> URL {
        try await devTools.browserSocket(port: port)
    }

    /// The linkC sessions each of `root`'s tabs belongs to, as the sweep last saw them.
    public func owners(in root: String) -> [String: Set<String>] {
        guard case .running(let running)? = instances[root] else { return [:] }
        return running.owners
    }

    /// The linkC sessions that have a tab open in `root`'s Chrome.
    public func sessionsUsing(_ root: String) -> Set<String> {
        guard case .running(let running)? = instances[root] else { return [] }
        return running.owners.values.reduce(into: Set<String>()) { $0.formUnion($1) }
    }

    /// Stops every Chrome and removes every browser file, for quitting: nothing waits, and nothing runs
    /// after linkC quits, so a Chrome still starting is stopped here too, and one that was told to
    /// stop and has not exited is killed.
    public func stopAll() {
        quitting = true
        // Forgotten first, so an exit reported at once is not taken for a crash and restarted.
        let all = instances
        instances.removeAll()
        for (root, instance) in all {
            switch instance {
            case .running(let running): running.process.stop()
            case .starting(let task): task.cancel()
            }
            removeBrowserFile(of: root)
        }
        for process in launching.values { process.stop() }
        launching.removeAll()
        for process in stopping.values.flatMap(\.values) where process.isRunning { process.kill() }
        stopping.removeAll()
    }

    /// Removes every browser file whose Chrome does not answer: one a linkC that crashed left behind.
    /// Run at launch: a start asked for before it ends waits for it.
    @discardableResult
    public func pruneStaleFiles() -> Task<Void, Never> {
        let devTools = self.devTools
        let files = self.files
        let task = Task {
            do {
                for removed in try await files.prune(answers: { await devTools.answers(port: $0) }) {
                    NSLog("[linkC browser] removed the browser file of %@: its Chrome does not answer", removed)
                }
            } catch {
                reportOnce("browser-file", "linkC could not clear old browser files in \(files.directory.path) — \(error.localizedDescription)")
            }
            pruning = nil
        }
        pruning = task
        return task
    }

    // MARK: - Sessions

    /// Notes which of `sessions` each tab may belong to (`Running.track`): the tab agent-browser has a
    /// session pinned to now (`tab_new` moves the pin), a popup by the tab that opened it. Once a
    /// session has a page of its own, closes the blank page Chrome opened at launch, once. Called on
    /// the coordinator's sweep; a call while one runs returns at once.
    public func trackTabs(sessions: Set<String>) async {
        guard !tracking else { return }
        tracking = true
        defer { tracking = false }
        let sessionPins = pins(of: sessions)
        for (root, instance) in instances {
            guard case .running(let running) = instance else { continue }
            let pages: [PageTarget]
            do {
                pages = try await devTools.pageTargets(port: running.port)
            } catch {
                reportOnce("tabs", "linkC could not list the browser's tabs for \(root) — \(error.localizedDescription)")
                continue
            }
            guard case .running(var current)? = instances[root], current.id == running.id else { continue }
            current.track(pages, pins: sessionPins)
            let open = Set(pages.map(\.id))
            let livePins = sessionPins.filter { open.contains($0.value) }
            var blankToClose: String?
            // A blank page a session is pinned to now, or ever was, has an owner: `track` records
            // every live pin as ownership, so that check covers both.
            if let blank = current.initialBlank,
               current.owners[blank] == nil,
               livePins.values.contains(where: { $0 != blank }) {
                current.initialBlank = nil
                blankToClose = blank
            }
            instances[root] = .running(current)
            if let blank = blankToClose {
                do {
                    try await devTools.closeTarget(blank, port: current.port)
                } catch {
                    reportOnce("blank-close", "linkC could not close the browser's initial blank page for \(root) — \(error.localizedDescription)")
                }
            }
        }
    }

    /// Closes the tabs `sessionId` leaves that no other session may own, and the tab it is pinned to
    /// now unless another session is pinned to it, then forgets its pinned tab.
    public func sessionEnded(_ sessionId: String) {
        let name = Self.sessionName(for: sessionId)
        let pinned = pinnedTarget(of: name)
        var closing: [(root: String, instance: UUID, port: Int, tabs: Set<String>)] = []
        for (root, instance) in instances {
            guard case .running(var running) = instance else { continue }
            var tabs = Set(running.release(sessionId))
            if let pinned, running.known.contains(pinned) { tabs.insert(pinned) }
            instances[root] = .running(running)
            if !tabs.isEmpty { closing.append((root, running.id, running.port, tabs)) }
        }
        let id = UUID()
        cleanups[id] = Task { [weak self] in
            guard let self else { return }
            let others = self.pins(of: self.attachedSessions()).values
            for entry in closing {
                for tab in entry.tabs.subtracting(others).sorted() {
                    guard case .running(let running)? = self.instances[entry.root], running.id == entry.instance else { break }
                    do {
                        try await self.devTools.closeTarget(tab, port: entry.port)
                    } catch {
                        self.reportOnce("tab-close", "linkC could not close a tab of the browser for \(entry.root) — \(error.localizedDescription)")
                    }
                }
            }
            self.removeTargetFile(of: name)
            self.cleanups.removeValue(forKey: id)
        }
    }

    /// Test seam: waits for every session end's cleanup and every start to finish.
    func settle() async {
        while true {
            if let next = cleanups.values.first {
                await next.value
            } else if let start = instances.values.lazy.compactMap({ if case .starting(let task) = $0 { task } else { nil } }).first {
                _ = await start.value
            } else {
                return
            }
        }
    }

    private func attachedSessions() -> Set<String> {
        instances.values.reduce(into: Set<String>()) { all, instance in
            if case .running(let running) = instance { all.formUnion(running.attached) }
        }
    }

    /// The tab agent-browser has each of `sessions` pinned to, where it has one.
    private func pins(of sessions: Set<String>) -> [String: String] {
        var pins: [String: String] = [:]
        for sessionId in sessions {
            guard let target = pinnedTarget(of: Self.sessionName(for: sessionId)) else { continue }
            pins[sessionId] = target
        }
        return pins
    }

    // MARK: - agent-browser's own state

    private func targetFile(of name: String) -> URL {
        agentBrowserHome.appendingPathComponent("\(name).target")
    }

    /// The target agent-browser has `name` pinned to, from its `<session>.target`; nil when the
    /// session never used the browser.
    private func pinnedTarget(of name: String) -> String? {
        let file = targetFile(of: name)
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        do {
            let object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any]
            return object?["targetId"] as? String
        } catch {
            reportOnce("target-file", "linkC could not read agent-browser's \(file.path) — \(error.localizedDescription)")
            return nil
        }
    }

    private func removeTargetFile(of name: String) {
        let file = targetFile(of: name)
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            reportOnce("target-file", "linkC could not remove agent-browser's \(file.path) — \(error.localizedDescription)")
        }
    }

    // MARK: - The browser file

    private func writeBrowserFile(root: String, port: Int) throws {
        do {
            try files.write(BrowserFile(root: root, port: port))
        } catch {
            throw StartFailure.other("could not write the browser file \(files.file(for: root).path): \(error.localizedDescription)")
        }
    }

    private func removeBrowserFile(of root: String) {
        do {
            try files.remove(root: root)
        } catch {
            reportOnce("browser-file", "linkC could not remove the browser file \(files.file(for: root).path), so agents in \(root) may look for a browser that has stopped — \(error.localizedDescription)")
        }
    }

    // MARK: - Chrome

    /// A Chrome that died, started again on the port agents have.
    private struct Restart {
        let replacing: UUID
        let port: Int
        /// How it died, for the notice.
        let how: String
    }

    private func launch(repository root: String, restart: Restart? = nil) async -> Result<Running, StartFailure> {
        defer { launching.removeValue(forKey: root) }
        do {
            var running = try await launchChrome(for: root, port: restart?.port ?? 0)
            guard case .starting? = instances[root], !Task.isCancelled else {
                stop(running.process, id: running.id, project: root)
                return .failure(.stoppedWhileStarting)
            }
            do {
                let pages = try await devTools.pageTargets(port: running.port)
                running.known = Set(pages.map(\.id))
                if pages.count == 1 { running.initialBlank = pages[0].id }
            } catch {
                reportOnce("tabs", "linkC could not list the browser's tabs for \(root) — \(error.localizedDescription)")
            }
            do {
                try writeBrowserFile(root: root, port: running.port)
            } catch {
                stop(running.process, id: running.id, project: root)
                throw error
            }
            instances[root] = .running(running)
            onChange(root)
            if let restart {
                reportOnce("chrome-restarted", "The browser for \(root) stopped\(restart.how), and linkC started it again on the same port. Each agent's open tab there is gone; agent-browser's next call says to open a new one.")
            }
            return .success(running)
        } catch {
            // A start `stop` cancelled leaves the repository to whatever came after it.
            guard !Task.isCancelled else { return .failure(.stoppedWhileStarting) }
            let failure = error as? StartFailure ?? .other(error.localizedDescription)
            if case .starting? = instances[root] {
                instances.removeValue(forKey: root)
                failures[root] = failure.message(project: root)
            }
            removeBrowserFile(of: root)
            onChange(root)
            if let restart {
                reportOnce("chrome-restart-failed", "The browser for \(root) stopped\(restart.how) and could not start again on its port \(restart.port): \(failure.message(project: root))")
            }
            return .failure(failure)
        }
    }

    private enum StartFailure: Error {
        case chromeMissing(String)
        case inUse(pid: Int32)
        case leftoverWouldNotStop(pid: Int32)
        case ownWouldNotStop
        case portTaken(Int)
        case exited(log: String)
        case noPort
        case other(String)

        /// A start whose repository was stopped before Chrome came up.
        static let stoppedWhileStarting = StartFailure.other("it was stopped while it started")
        /// A start still waiting when linkC quit.
        static let quitting = StartFailure.other("linkC is quitting")

        func message(project: String) -> String {
            switch self {
            case .chromeMissing(let path):
                return "Google Chrome is not installed at \(path)."
            case .inUse(let pid):
                return "The browser profile for \(project) is held by another program's Chrome (pid \(pid))."
            case .leftoverWouldNotStop(let pid):
                return "A Chrome a previous linkC left running for \(project) (pid \(pid)) did not stop."
            case .ownWouldNotStop:
                return "The browser linkC stopped for \(project) did not exit, even when killed."
            case .portTaken(let port):
                return "Another program holds port \(port)."
            case .exited(let log):
                return "Google Chrome exited before it published its DevTools port for \(project)\(log.isEmpty ? "." : ": \(log)")"
            case .noPort:
                return "Google Chrome did not publish a DevTools port for \(project) within \(Int(SharedBrowser.portTimeout)) seconds."
            case .other(let reason):
                return "Google Chrome could not start for \(project) — \(reason)."
            }
        }
    }

    /// Asks a Chrome to quit without waiting; until it exits, the repository's next start waits for it.
    private func stop(_ process: any SharedBrowserProcess, id: UUID, project: String) {
        process.stop()
        if process.isRunning { stopping[project, default: [:]][id] = process }
    }

    /// Waits for `project`'s own Chromes that were told to stop and have not exited: a new Chrome on
    /// their profile would abort, and their lock names linkC as the parent, which reads as another
    /// program's. One still running after `stopTimeout` is killed.
    private func awaitStopping(in project: String) async throws {
        func stillRunning() -> [any SharedBrowserProcess] {
            stopping[project] = stopping[project]?.filter { $0.value.isRunning }
            if stopping[project]?.isEmpty == true { stopping.removeValue(forKey: project) }
            return stopping[project].map { Array($0.values) } ?? []
        }
        guard !stillRunning().isEmpty else { return }
        let deadline = now().addingTimeInterval(Self.stopTimeout)
        while !stillRunning().isEmpty, now() < deadline { try await sleep(0.05) }
        let stuck = stillRunning()
        guard !stuck.isEmpty else { return }
        NSLog("[linkC browser] %@: the Chrome linkC stopped had not exited after %.0f s; killing it", project, Self.stopTimeout)
        for process in stuck { process.kill() }
        let killDeadline = now().addingTimeInterval(1)
        while !stillRunning().isEmpty, now() < killDeadline { try await sleep(0.05) }
        guard stillRunning().isEmpty else { throw StartFailure.ownWouldNotStop }
    }

    /// Starts Chrome for `project` on `port`, or on a port Chrome picks when it is 0.
    private func launchChrome(for project: String, port asked: Int) async throws -> Running {
        guard launcher.isExecutable(chromePath) else { throw StartFailure.chromeMissing(chromePath) }
        let profile = Self.profileDirectory(for: project, in: applicationSupport)
        let portFile = profile.appendingPathComponent("DevToolsActivePort")
        let log = Self.logFile(for: project, in: applicationSupport)
        do {
            try FileManager.default.createDirectory(at: profile, withIntermediateDirectories: true)
        } catch {
            throw StartFailure.other("could not create \(profile.path): \(error.localizedDescription)")
        }
        try await awaitStopping(in: project)
        try await stopLeftover(in: profile)
        if FileManager.default.fileExists(atPath: portFile.path) {
            do {
                try FileManager.default.removeItem(at: portFile)
            } catch {
                throw StartFailure.other("could not remove the old \(portFile.path): \(error.localizedDescription)")
            }
        }
        let id = UUID()
        let process: any SharedBrowserProcess
        try Task.checkCancellation()
        do {
            process = try launcher.launch(
                executable: chromePath,
                // A blank first page, not Chrome's new-tab page: with that, the first pinned attach adds
                // one more blank tab. Once an attached session has another live page, linkC closes this
                // initial one unless a session has used it.
                arguments: ["--headless=new", "--remote-debugging-port=\(asked)", "--user-data-dir=\(profile.path)",
                            "--no-first-run", "--no-default-browser-check", "about:blank"],
                log: log,
                onExit: { [weak self] status in self?.chromeExited(repository: project, id: id, status: status) })
        } catch {
            throw StartFailure.other(error.localizedDescription)
        }
        launching[project] = process
        do {
            let port = try await waitForPort(asked, in: portFile, of: process, log: log)
            return Running(id: id, process: process, port: port, known: [])
        } catch {
            stop(process, id: id, project: project)
            throw error
        }
    }

    /// The port Chrome listens on. For a port it picks (`asked` 0) Chrome writes it to
    /// `DevToolsActivePort`. For a port it was given it writes no file, only `DevTools listening on
    /// ws://127.0.0.1:<port>/…` on stderr, the line Puppeteer reads too; when another program holds
    /// that port on 127.0.0.1 it logs the failed bind and listens on ::1 instead.
    private func waitForPort(_ asked: Int, in file: URL, of process: any SharedBrowserProcess, log: URL) async throws -> Int {
        let deadline = now().addingTimeInterval(Self.portTimeout)
        while true {
            if asked == 0 {
                if let text = try? String(contentsOf: file, encoding: .utf8),
                   let first = text.split(whereSeparator: \.isNewline).first,
                   let port = Int(first), (1...65_535).contains(port) {
                    return port
                }
            } else if let said = try? String(contentsOf: log, encoding: .utf8) {
                if said.contains("DevTools listening on ws://127.0.0.1:\(asked)/") { return asked }
                if said.contains("Address already in use") { throw StartFailure.portTaken(asked) }
            }
            guard process.isRunning else { throw StartFailure.exited(log: Self.lastLine(of: log)) }
            guard now() < deadline else { throw StartFailure.noPort }
            try await sleep(0.05)
        }
    }

    private static func lastLine(of log: URL) -> String {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return "" }
        return text.split(whereSeparator: \.isNewline).last { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { String($0.prefix(300)) } ?? ""
    }

    /// A linkC that crashed leaves its Chrome running under launchd, holding the profile's
    /// `SingletonLock`, and a second Chrome on that profile aborts. That leftover — Chrome named in
    /// the lock, on this profile, with launchd as its parent — is stopped. A Chrome on this profile
    /// whose parent is alive belongs to someone else and is left alone.
    private func stopLeftover(in profile: URL) async throws {
        let lock = profile.appendingPathComponent("SingletonLock")
        guard let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: lock.path),
              let pidText = destination.split(separator: "-").last, let pid = Int32(pidText),
              let arguments = processes.arguments(of: pid),
              arguments.contains("--user-data-dir=\(profile.path)") else { return }
        guard processes.parent(of: pid) == 1 else { throw StartFailure.inUse(pid: pid) }
        NSLog("[linkC browser] stopping the Chrome a previous linkC left running on %@ (pid %d)", profile.path, pid)
        for signal in [SIGTERM, SIGKILL] {
            processes.signal(pid, signal)
            for _ in 0..<50 {
                if processes.arguments(of: pid) == nil { return }
                try? await sleep(0.1)
            }
        }
        throw StartFailure.leftoverWouldNotStop(pid: pid)
    }

    /// A Chrome linkC did not stop has exited. It is started again at once on the same port, so the
    /// agents' agent-browser reconnects on its next call and the browser file stays right. Not again
    /// within a minute: one that keeps dying is left down, and its browser file goes.
    private func chromeExited(repository root: String, id: UUID, status: Int32?) {
        stopping[root]?.removeValue(forKey: id)
        if stopping[root]?.isEmpty == true { stopping.removeValue(forKey: root) }
        guard case .running(let running)? = instances[root], running.id == id else { return }
        instances.removeValue(forKey: root)
        let how = status.map { " (exit status \($0))" } ?? ""
        if let last = restarts[root], now().timeIntervalSince(last) < Self.retryDelay {
            failures[root] = "Google Chrome stopped again\(how) within a minute of linkC starting it again, so it was left down."
            removeBrowserFile(of: root)
            onChange(root)
            reportOnce("chrome-stopped-again", "The browser for \(root) stopped again\(how) within a minute of linkC starting it again, so it was left down. Reconnect from its Browser tab to start it again.")
            return
        }
        restarts[root] = now()
        let restart = Restart(replacing: id, port: running.port, how: how)
        instances[root] = .starting(Task { await self.launch(repository: root, restart: restart) })
        onChange(root)
    }

    private func reportOnce(_ kind: String, _ message: String) {
        NSLog("[linkC browser] %@", message)
        if reportedKinds.insert(kind).inserted { report(message) }
    }

    // MARK: - Repository roots

    /// The folder every checkout of `cwd`'s repository shares a browser under: the parent of git's
    /// common folder, so a linked worktree and a subfolder give the main checkout. Outside a
    /// repository, the folder itself. Throws when git cannot answer for a folder inside one.
    public nonisolated static func repositoryRoot(of cwd: String, runner: any ProcessRunner, git: String?) async throws -> String {
        let folder = ProjectPath.canonical(cwd)
        guard GitClient.isRepository(URL(fileURLWithPath: folder)) else { return folder }
        guard let git else { throw LinkCError.process("git was not found in \(GitClient.candidatePaths.joined(separator: ", "))") }
        let result = try await runner.runCapturing(
            git, args: ["-C", folder, "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd: nil, timeout: 10)
        let common = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result.status == 0, !common.isEmpty else {
            throw LinkCError.process("git rev-parse --git-common-dir failed in \(folder): \(result.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
        }
        let url = URL(fileURLWithPath: common)
        return ProjectPath.canonical(url.lastPathComponent == ".git" ? url.deletingLastPathComponent().path : url.path)
    }

    static func profileDirectory(for project: String, in applicationSupport: URL) -> URL {
        browserFolder(in: applicationSupport).appendingPathComponent(BrowserFiles.digest(of: project), isDirectory: true)
    }

    static func logFile(for project: String, in applicationSupport: URL) -> URL {
        browserFolder(in: applicationSupport).appendingPathComponent("\(BrowserFiles.digest(of: project)).log")
    }

    private static func browserFolder(in applicationSupport: URL) -> URL {
        applicationSupport.appendingPathComponent("browser", isDirectory: true)
    }
}

/// What a repository's Chrome is doing, as its Browser tab shows it.
public enum BrowserState: Equatable, Sendable {
    case starting
    case running(port: Int)
    /// Not running: it failed to start, or stopped by itself. The text says why.
    case failed(String)

    /// What a Browser pane shows: its repository's Chrome once the repository is known and has one; why
    /// the repository could not be found, when it could not; else that Chrome is starting. A repository
    /// nothing was asked to start (`asked` false) has no Chrome coming, so it is never "starting".
    public static func shown(root: String?, status: BrowserState?, rootFailure: String?, asked: Bool) -> BrowserState {
        guard let root else { return rootFailure.map(BrowserState.failed) ?? .starting }
        if let status { return status }
        return asked ? .starting : .failed("linkC has not started a browser for \(root).")
    }
}

/// What a project's Browser does once its repository root is found.
public enum BrowserRootStep: Equatable, Sendable {
    /// `+ → Browser` came before the root was found: the add finishes now, flag set and Chrome started.
    case finishAdd
    /// Added earlier, and no Chrome started yet: it starts now.
    case start
    case nothing

    /// `adding`: the project's `+ → Browser` waits for its root. `added`: the repository's Browser is
    /// added. `hasState`: its Chrome is starting, running or failed already.
    public static func afterRootFound(adding: Bool, added: Bool, hasState: Bool) -> BrowserRootStep {
        if adding { return .finishAdd }
        return added && !hasState ? .start : .nothing
    }
}
