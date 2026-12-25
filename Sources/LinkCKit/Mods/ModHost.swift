import AppKit
import Foundation
import Observation
import os

/// Whether a mod is running.
public enum ModState: Equatable, Sendable {
    /// Loaded, registered and listening.
    case on
    /// Turned off by the user.
    case off
    /// A repo mod the user has not trusted: not run.
    case declined
    /// Turned itself off by failing: `ModStatus.lastError` says how.
    case error
}

/// One mod as Settings > Mods shows it.
public struct ModStatus: Identifiable, Equatable, Sendable {
    public let id: ModID
    public let state: ModState
    /// `mod <name>: <message> (<file>:<line>)`, the last time the mod failed.
    public let lastError: String?
    public let version: String?
    public let description: String?
    public let permissions: [ModPermission]
    public let folder: URL
    /// Why a declined repo mod waits for the owner, when it is more than "not asked yet": "Its code changed
    /// since you trusted it."
    public private(set) var note: String? = nil

    public var name: String { id.name }
    public var scope: ModScope { id.scope }

    /// The project folder's name, for a repo mod.
    public var projectName: String? {
        scope.project.map { URL(fileURLWithPath: $0).lastPathComponent }
    }

    /// "user", or "repo roblox-automation".
    public var scopeLabel: String { projectName.map { "repo \($0)" } ?? "user" }

    /// "on", "off", "declined" or "error".
    public var stateLabel: String {
        switch state {
        case .on: return "on"
        case .off: return "off"
        case .declined: return "declined"
        case .error: return "error"
        }
    }

    /// "tab, events", or "no permissions".
    public var permissionsLabel: String {
        permissions.isEmpty ? "no permissions" : permissions.map(\.rawValue).joined(separator: ", ")
    }

    public var isOn: Bool { state == .on }

    /// A declined repo mod has a "trust" button, and no toggle: trusting it is what runs it.
    public var canTrust: Bool { state == .declined }
    public var canToggle: Bool { state != .declined }
}

/// What the trust prompt asks: "Trust mod "progress" from roblox-automation?", why it asks, and what the mod
/// can do.
public struct ModTrustRequest: Equatable, Sendable {
    /// Why the owner is asked.
    public enum Reason: Equatable, Sendable {
        /// Nobody has answered about this mod, or the answer is older than the code hash.
        case firstAsk
        /// The owner answered about other code of this mod.
        case codeChanged(previously: ModTrustStore.Answer)
    }

    public let mod: ModID
    public let manifest: ModManifest
    public let reason: Reason
    /// Each `exec` command with the program it was found at: what runs if the mod is trusted.
    public let commands: [String: ModPinnedProgram]

    public init(mod: ModID, manifest: ModManifest, reason: Reason = .firstAsk, commands: [String: ModPinnedProgram] = [:]) {
        self.mod = mod
        self.manifest = manifest
        self.reason = reason
        self.commands = commands
    }

    /// "Its code changed since you trusted it." for a mod asked about again; nil for a first ask.
    public var why: String? {
        switch reason {
        case .firstAsk: return nil
        case .codeChanged(let previously): return "Its code changed since you \(previously == .trusted ? "trusted" : "declined") it."
        }
    }

    public var projectName: String {
        mod.scope.project.map { URL(fileURLWithPath: $0).lastPathComponent } ?? ""
    }

    public var title: String { #"Trust mod "\#(manifest.name)" from \#(projectName)?"# }

    /// "It can: add a tab, read files in this repo, receive agent data."
    public var detail: String { manifest.capabilitySummary(pinning: commands.mapValues(\.path)) }

    /// The body of the prompt: why it asks (when it is not the first time), what the mod is and can do, and
    /// what trusting means.
    public var message: String {
        [why, "Version \(manifest.version). \(detail)",
         "A repo mod is code the repo ships. linkC runs it only if you trust it, and asks again when its code changes."]
            .compactMap { $0 }.joined(separator: "\n\n")
    }
}

/// Runs linkC mods: finds the folders, checks `mod.json` and trust, runs each mod's `index.ts` in a
/// `JSVirtualMachine` and on a thread of its own, hands them events, runs their commands, reloads them
/// when their files change, and turns off, loudly, any that fail or run too long.
///
/// The host is on the main actor and never waits there for a mod. What it wants of a mod waits in the mod's `ModLane`
/// and is called one at a time; what a call came to (toasts, a page's data, what a render drew) is applied here when
/// the call has ended, if the mod still runs.
///
/// What a mod can do is a list of capabilities (`ModCapability`) building its `$`; what a mod has
/// registered is one table per mod (`ModRegistrations`); permissions are checked in `ModAPI.define`.
@MainActor
@Observable
public final class ModHost {
    @MainActor
    public struct Configuration {
        /// The 250 ms of the spec.
        public nonisolated static let defaultTimeLimit: TimeInterval = 0.25

        public var userModsDirectory: URL
        /// Where `$.store` keeps its files.
        public var storeDirectory: URL
        /// Where agents' posts to mods are written (by `linkc-mcp`) and where the host lists the mods that
        /// run, for it to read.
        public var posts: ModPostLocation
        public var trust: ModTrustStore
        public var transformer: ModTransformer
        public var clock: any Clock<Duration>
        /// Seconds on a monotonic clock, for how often a mod may show a message. Never the wall clock: that
        /// can be set back.
        public var uptime: @MainActor () -> TimeInterval
        /// Where the host notes what is worth a look but is not an error (a slow handler).
        public var log: @MainActor (String) -> Void
        /// How long after the last change to a mod's files it reloads.
        public var reloadDelay: Duration
        /// How long one entry into a mod's JavaScript may take.
        public var timeLimit: TimeInterval
        public var builtInShortcuts: Set<ModShortcut>
        /// Starts watching a folder tree; `onChange` may run on any thread.
        public var watch: @MainActor (_ root: URL, _ filter: ModWatchFilter, _ onChange: @escaping @Sendable () -> Void) throws -> any ModFolderWatching
        /// Every session linkC has, for `$.session.list()` (the host narrows it to what a mod may see).
        public var sessions: @MainActor () -> [ModSessionSnapshot]
        /// Delivers `text` to the session with this id, from the mod, the way linkC delivers a message. The
        /// host has checked the mod may reach it; throws when delivery fails.
        public var sendToSession: @MainActor (_ session: String, _ text: String, _ mod: ModID) throws -> Void
        /// Asks the user about a repo mod. True: trust it.
        public var askTrust: @MainActor (ModTrustRequest) async -> Bool
        /// Shows a message: a mod's `$.toast`, or a failure.
        public var toast: @MainActor (ModToast) -> Void
        /// Plays the macOS system sound with this name (one of `ModSounds.names`) for this mod: its `$.sound`. A
        /// sound that cannot be played is said, naming the mod, not ignored.
        public var playSound: @MainActor (_ sound: String, _ mod: ModID) -> Void
        /// What `$.open`, `$.http.fetch` and `$.exec` reach: the workspace, the network and this Mac's programs.
        /// The workspace opens nothing until the linkC app hands in its own.
        public var connectors: ModConnectors = .live(workspace: UnavailableModWorkspace())
        /// Finds the mod folders: every mod of the user's folder and of each project. Only `ModCheck` changes
        /// it, to load the one folder it was asked about.
        var discover: @Sendable (_ userMods: URL, _ projects: [String]) -> [ModCandidate] = { ModLoader.discover(userMods: $0, projects: $1) }
        /// Where a mod's failure goes in the system log. `ModCheck` prints each failure itself, and changes it so
        /// that it is not also said in the log's own format.
        var logFailure: (String) -> Void = { NSLog("[linkC] %@", $0) }

        public init(
            userModsDirectory: URL, storeDirectory: URL, posts: ModPostLocation, trust: ModTrustStore, transformer: ModTransformer,
            clock: any Clock<Duration> = ContinuousClock(), uptime: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
            log: @escaping @MainActor (String) -> Void = { NSLog("[linkC] %@", $0) }, reloadDelay: Duration = .milliseconds(300),
            timeLimit: TimeInterval = Configuration.defaultTimeLimit, builtInShortcuts: Set<ModShortcut> = ModShortcut.builtIn,
            watch: @escaping @MainActor (URL, ModWatchFilter, @escaping @Sendable () -> Void) throws -> any ModFolderWatching = {
                try FSEventsFolderWatcher(directory: $0, filter: $1, onChange: $2)
            },
            sessions: @escaping @MainActor () -> [ModSessionSnapshot] = { [] },
            sendToSession: @escaping @MainActor (String, String, ModID) throws -> Void = { _, _, _ in
                throw ModFailure(message: "this linkC cannot send to sessions")
            },
            askTrust: @escaping @MainActor (ModTrustRequest) async -> Bool,
            toast: @escaping @MainActor (ModToast) -> Void,
            playSound: @escaping @MainActor (String, ModID) -> Void
        ) {
            self.userModsDirectory = userModsDirectory
            self.storeDirectory = storeDirectory
            self.posts = posts
            self.trust = trust
            self.transformer = transformer
            self.clock = clock
            self.uptime = uptime
            self.log = log
            self.reloadDelay = reloadDelay
            self.timeLimit = timeLimit
            self.builtInShortcuts = builtInShortcuts
            self.watch = watch
            self.sessions = sessions
            self.sendToSession = sendToSession
            self.askTrust = askTrust
            self.toast = toast
            self.playSound = playSound
        }
    }

    private struct Entry {
        var candidate: ModCandidate
        var state: ModState
        /// The running mod: from before its `register` is called, while `state` is still `off`.
        var lane: ModLane?
        var lastError: ModFailure?
        /// `ModStatus.note`.
        var note: String?
        /// The `load` that made this entry; nil once something else decided what becomes of the mod. A load goes on
        /// after each wait only while its number is here.
        var load: Int?
    }

    /// A mod on its way out: its last call may still run, and its `unregister` after it.
    private struct Ending {
        let lane: ModLane
        /// Ends it on its own thread. Does not need the main actor.
        let last: Task<ModCallResult, Never>
        /// Says what its `unregister` said, and returns how it failed.
        let reported: Task<ModFailure?, Never>
    }

    /// Every mod found, user mods first, then repo mods by project and name.
    public private(set) var mods: [ModStatus] = []
    /// What the mods that are on have drawn, in the order of `mods` and then of registration. Changes only
    /// when a mod draws something different.
    public private(set) var surfaces: [ModSurface] = []
    /// The themes the mods that are on define, by mod name and then theme name. Changes only when a theme
    /// does.
    public private(set) var themes: [ModTheme] = []
    /// The badges mods that are on put on sessions (`$.session.label`), by session id, in the order of `mods`.
    /// Changes only when a label does.
    public private(set) var sessionLabels: [String: [ModSessionLabel]] = [:]
    /// Set while no mod can run because the saved trust answers cannot be read; `resetTrustData()` ends it.
    public private(set) var trustProblem: String?
    /// Whether the first pass over the mod folders has ended: before it, a mod's tab may be missing only because
    /// its mod has not loaded yet.
    public private(set) var hasLoaded = false

    @ObservationIgnored private let configuration: Configuration
    @ObservationIgnored private let gate = ModMainGate()
    @ObservationIgnored private var entries: [ModID: Entry] = [:]
    @ObservationIgnored private var endings: [ModID: Ending] = [:]
    @ObservationIgnored private var loads = 0
    /// How many times a mod was started: each run numbers what it draws from a range of its own.
    @ObservationIgnored private var starts = 0
    @ObservationIgnored private var projects: [String] = []
    @ObservationIgnored private var watchers: [String: any ModFolderWatching] = [:]
    @ObservationIgnored private var unwatchable: Set<String> = []
    /// What each mod's surfaces last drew, for the mods that are on.
    @ObservationIgnored private var drawn: [ModID: [ModSurface]] = [:]
    /// Where each mod's web page shows: its tab, then its canvas section if it asked for one.
    @ObservationIgnored private var webSurfaces: [ModID: [ModSurface]] = [:]
    /// Mods being loaded again whose old tabs and panels stay on screen until the new ones are drawn.
    @ObservationIgnored private var keptOnScreen: Set<ModID> = []
    @ObservationIgnored private var reportedTrustProblem: String?
    /// What `mods.json` last said, for the writes that would say the same again.
    @ObservationIgnored private var published: [PublishedMod]?
    @ObservationIgnored private var reportedPublishProblem: String?
    @ObservationIgnored private var toastLimiter = ModToastLimiter()
    /// Sounds are held to the same rate as messages, in an allowance of their own.
    @ObservationIgnored private var soundLimiter = ModToastLimiter()
    /// linkC is quitting: a pass that was reading the folders loads nothing.
    @ObservationIgnored private var hasStopped = false
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var syncRequested = false
    /// The login shell's `PATH`, once it has been read: it is read once.
    @ObservationIgnored private var loginPath: String?
    /// The reload waiting out its delay, or running: tests wait on it.
    @ObservationIgnored private(set) var pendingSync: Task<Void, Never>?

    /// Fails when this macOS cannot time-limit JavaScript, or Sucrase cannot start: no mod runs then, and
    /// the app says why.
    public init(configuration: Configuration) throws {
        self.configuration = configuration
        try ModMachine.requireSupport()
    }

    // MARK: - Finding and loading

    /// Reads every folder and starts watching them. `projects` are the project folders whose repo mods
    /// load.
    public func start(projects: [String]) async {
        self.projects = Self.canonical(projects)
        await sync()
    }

    /// The project list changed: repo mods of projects that left unload, those of new ones load.
    public func setProjects(_ projects: [String]) async {
        let canonical = Self.canonical(projects)
        guard canonical != self.projects else { return }
        self.projects = canonical
        await sync()
    }

    /// Looks at every mod folder again: new mods load, gone ones unload, changed ones reload.
    public func rescan() async {
        await sync()
    }

    private static func canonical(_ paths: [String]) -> [String] {
        var seen: Set<String> = []
        return paths.map(ProjectPath.canonical).filter { seen.insert($0).inserted }
    }

    /// One pass: bring the loaded mods in line with the folders. Overlapping calls fold into one more pass.
    private func sync() async {
        if syncing {
            syncRequested = true
            return
        }
        syncing = true
        defer { syncing = false }
        repeat {
            syncRequested = false
            // Off the main thread: it reads every mod's folder, at each change in any of them.
            let found = await Task.detached(priority: .userInitiated) { [discover = configuration.discover, folder = configuration.userModsDirectory, projects] in
                discover(folder, projects)
            }.value
            guard !hasStopped else { return }
            let foundIDs = Set(found.map(\.id))
            if let problem = configuration.trust.unreadable {
                holdAll(found, because: problem)
                rewatch()
                publish()
                continue
            }
            let gone = entries.keys.filter { !foundIDs.contains($0) }
            for id in gone {
                end(id)
                entries[id] = nil
            }
            for id in gone { await ended(id) }
            for candidate in found.sorted(by: Self.loadsBefore) {
                if let entry = entries[candidate.id], entry.candidate.fingerprint == candidate.fingerprint { continue }
                await load(candidate)
            }
            rewatch()
            publish()
        } while syncRequested
        if !hasLoaded { hasLoaded = true }
    }

    /// With the trust answers unreadable nothing runs: every mod is listed off with why, and the user is
    /// told once.
    private func holdAll(_ found: [ModCandidate], because problem: String) {
        let failure = ModFailure(message: "turned off: \(problem), so no mod runs until they are reset in Settings > Mods")
        for id in Array(entries.keys) where !found.contains(where: { $0.id == id }) {
            end(id)
            entries[id] = nil
        }
        for candidate in found {
            end(candidate.id)
            entries[candidate.id] = Entry(candidate: candidate, state: .off, lastError: failure)
        }
        if reportedTrustProblem != problem {
            reportedTrustProblem = problem
            NSLog("[linkC] mods are off: %@", problem)
            configuration.toast(ModToast(mod: nil, text: "mods are off: \(problem)", tone: .error))
        }
    }

    /// The order mods load in: user mods, then repo mods by project, each by name, so a shortcut clash is
    /// always settled the same way.
    private static func loadsBefore(_ lhs: ModCandidate, _ rhs: ModCandidate) -> Bool {
        func key(_ candidate: ModCandidate) -> (Int, String, String) {
            (candidate.id.scope == .user ? 0 : 1, candidate.id.scope.project ?? "", candidate.id.name)
        }
        return key(lhs) < key(rhs)
    }

    /// Reads the mod's code once, asks about it if it is a repo mod's, and runs it: the code that runs is the
    /// code that was read and, for a repo mod, hashed and answered about. `snapshot` is code read already
    /// (Settings > Mods' Trust button has just trusted it).
    ///
    /// A run of the mod that is still going is ended first, and what its `unregister` failed with is kept as the
    /// mod's last error. The new run starts when the old one is gone, so the two never have the mod's store or its
    /// post folder at once.
    private func load(_ candidate: ModCandidate, snapshot taken: ModCodeSnapshot? = nil) async {
        let id = candidate.id
        end(id, toLoadAgain: true)
        loads += 1
        let load = loads
        entries[id] = Entry(candidate: candidate, state: .off, load: load)
        defer { if entries[id]?.load == load, entries[id]?.state != .on { clearScreen(of: id) } }
        let ending = await ended(id)
        guard entries[id]?.load == load else { return }
        entries[id]?.lastError = ending
        guard !configuration.trust.isTurnedOff(id) else { return }

        let snapshot: ModCodeSnapshot
        let manifest: ModManifest
        do {
            snapshot = try taken ?? ModCodeSnapshot.take(of: candidate.folder)
            guard let data = snapshot.files[ModManifest.fileName] else {
                throw ModFailure(message: "mod.json not found", file: ModManifest.fileName)
            }
            manifest = try ModManifest.parse(data, folderName: id.name)
            if id.scope.project != nil, manifest.permissions.contains(.theme) {
                throw ModFailure(message: #"permission "theme" is for user mods only"#, file: ModManifest.fileName)
            }
        } catch {
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"), toast: id.scope.project == nil)
            return
        }
        let programs: Programs
        do {
            programs = try await self.programs(for: manifest)
        } catch {
            guard entries[id]?.load == load else { return }
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"), toast: id.scope.project == nil)
            return
        }
        guard entries[id]?.load == load else { return }
        if let project = id.scope.project {
            guard await isTrusted(id, manifest: manifest, code: snapshot, programs: programs, in: project) else { return }
        }
        // The trust prompt and program resolution suspend. The user may have turned the mod off or
        // removed its project while either was in progress.
        guard !configuration.trust.isTurnedOff(id),
              id.scope.project.map({ projects.contains($0) }) ?? true,
              entries[id]?.load == load else { return }
        await start(candidate, manifest: manifest, code: snapshot, programs: programs)
    }

    /// Where a mod's `exec` commands are, and the `PATH` they run with.
    private struct Programs {
        var commands: [String: ModPinnedProgram] = [:]
        var path: String?
    }

    /// Finds each `exec` command of `manifest`, as the mod loads, and pins it with the SHA-256 of its bytes: the
    /// programs found are what the trust prompt shows and what runs. A command that is not there, or cannot be
    /// read, fails the mod. The login shell's `PATH` is read once.
    private func programs(for manifest: ModManifest) async throws -> Programs {
        guard manifest.permissions.contains(.exec) else { return Programs() }
        let path = try await readLoginPath()
        let found = try ModCommandResolver.resolve(manifest.execCommands, path: path)
        // A program can be large: its bytes are read off the main thread.
        let pinned = try await Task.detached(priority: .userInitiated) { try ModCommandResolver.pin(found) }.value
        return Programs(commands: pinned, path: path)
    }

    private func readLoginPath() async throws -> String {
        if let loginPath { return loginPath }
        let read = try await configuration.connectors.loginPath()
        loginPath = read
        return read
    }

    /// Whether the owner trusts this repo mod, code and all: from the answer kept for exactly this code, or
    /// by asking. The answer is about `code`, which is what runs if it is yes, so code that changes while the
    /// owner is asked about it is not run in place of what they saw: the folder is looked at again, and the
    /// new code is asked about next.
    private func isTrusted(_ id: ModID, manifest: ModManifest, code: ModCodeSnapshot, programs: Programs, in project: String) async -> Bool {
        switch configuration.trust.answer(for: manifest, codeHash: code.hash, in: project, pinning: programs.commands) {
        case .trusted?:
            return true
        case .declined?:
            entries[id]?.state = .declined
            publish()
            return false
        case nil:
            let earlier = configuration.trust.answerBeforeCodeChanged(for: manifest, codeHash: code.hash, in: project)
            let request = ModTrustRequest(
                mod: id, manifest: manifest, reason: earlier.map { .codeChanged(previously: $0) } ?? .firstAsk, commands: programs.commands)
            entries[id]?.state = .declined
            entries[id]?.note = request.why
            // Nothing of the code that ran before stays up while the owner is asked about the new.
            clearScreen(of: id)
            publish()
            let trusted = await configuration.askTrust(request)
            configuration.trust.record(
                trusted ? .trusted : .declined, for: manifest, codeHash: code.hash, in: project, pinning: programs.commands)
            if let candidate = entries[id]?.candidate, ModLoader.fingerprint(of: candidate.folder) != candidate.fingerprint {
                configuration.log("mod \(id.name): its code changed while you were asked about it, so the new code is asked about next")
                rescanSoon()
            }
            if trusted { entries[id]?.note = nil }
            return trusted
        }
    }

    /// Starts the mod on a thread of its own, calls its `register` and draws what it added. A failure turns the mod off.
    private func start(_ candidate: ModCandidate, manifest: ModManifest, code: ModCodeSnapshot, programs: Programs) async {
        let id = candidate.id
        toastLimiter.forget(id.id)
        soundLimiter.forget(id.id)
        starts += 1
        let lane = ModLane(id: id)
        let (links, firstAction) = (links(for: lane), starts << 32)
        let (timeLimit, transformer, connectors) = (configuration.timeLimit, configuration.transformer, configuration.connectors)
        let storeFile = ModStore.file(in: configuration.storeDirectory, for: id)
        let postFolder = configuration.posts.folder(for: id)
        lane.worker = ModWorker(name: id.name) {
            ModRuntime(
                id: id, manifest: manifest, folder: candidate.folder, snapshot: code, machine: try ModMachine(timeLimit: timeLimit),
                transformer: transformer, store: ModStore(file: storeFile), postFolder: postFolder, connectors: connectors,
                commands: programs.commands, execPath: programs.path, firstAction: firstAction, links: links)
        }
        entries[id]?.lane = lane
        guard await make(.register, in: lane) else { return }
        entries[id]?.state = .on
        webSurfaces[id] = nil
        if manifest.permissions.contains(.web) {
            let files = code.files.filter { $0.key.hasPrefix("web/") }
            webSurfaces[id] = [webSurface(.tab, title: manifest.name, files: files, of: lane)]
            addCanvasPage(of: lane)
        }
        if lane.registered.hasSurfaces {
            guard await make(.render, in: lane) else { return }
        } else {
            drawn[id] = nil
        }
        keptOnScreen.remove(id)
        lane.open()
        publish()
        pump(lane)
    }

    /// What the mod in `lane` may ask of the host.
    private func links(for lane: ModLane) -> ModRuntime.Links {
        let id = lane.id
        let configuration = configuration
        return ModRuntime.Links(
            gate: gate,
            claimShortcut: { [weak self, weak lane] shortcut in
                if let owner = self?.owner(of: shortcut) { return owner }
                lane?.shortcuts.insert(shortcut)
                return nil
            },
            watch: { [weak self, weak lane] folder, token in
                // A mod on its way out hears of no change, so what its `unregister` watches is not.
                guard let lane, lane.phase != .closed else { return }
                lane.keep(try configuration.watch(folder, .inside(folder)) { [weak self, weak lane] in
                    Task { @MainActor in
                        guard let self, let lane, self.isRunning(lane) else { return }
                        lane.add(watch: token)
                        self.pump(lane)
                    }
                })
            },
            watchPosts: { [weak self, weak lane] folder in
                guard let lane, lane.phase != .closed else { return }
                lane.keep(try configuration.watch(folder, .inside(folder)) { [weak self, weak lane] in
                    Task { @MainActor in
                        guard let self, let lane, self.isRunning(lane) else { return }
                        lane.addPostSearch()
                        self.pump(lane)
                    }
                })
            },
            sessions: { [weak self] in self?.sessions(visibleTo: id) ?? [] },
            sendToSession: { [weak self] session, text in
                guard let self else { throw ModFailure(message: "linkC is shutting down") }
                try self.send(text, toSession: session, from: id)
            },
            failedLater: { [weak self, weak lane] failure in
                Task { @MainActor in
                    guard let self, let lane, self.isRunning(lane) else { return }
                    self.fail(id, failure)
                }
            },
            ended: { [weak self, weak lane] token, outcome in
                Task { @MainActor in
                    guard let self, let lane, self.isRunning(lane) else { return }
                    lane.add(settling: token, outcome)
                    self.pump(lane)
                }
            })
    }

    /// Who uses `shortcut`: linkC, or a mod that runs.
    private func owner(of shortcut: ModShortcut) -> String? {
        if configuration.builtInShortcuts.contains(shortcut) { return "linkC" }
        for entry in entries.values {
            if let lane = entry.lane, lane.shortcuts.contains(shortcut) { return "mod \(lane.id.name)" }
        }
        return nil
    }

    /// Ends a mod that runs. From here on nothing it is doing has any effect, and nothing waits for it; its `unregister`
    /// is then called on its own thread (a mod that failed is not called again) and its JavaScript goes. `ended` waits
    /// for that. A mod that is only loaded again keeps its place on screen until the new one is drawn.
    private func end(_ id: ModID, toLoadAgain: Bool = false, callingUnregister: Bool = true) {
        entries[id]?.load = nil
        if toLoadAgain, entries[id]?.state == .on {
            keptOnScreen.insert(id)
        } else if !toLoadAgain {
            clearScreen(of: id)
        }
        guard let lane = entries[id]?.lane else { return }
        entries[id]?.lane = nil
        let last = lane.close(callingUnregister: callingUnregister)
        endings[id] = Ending(lane: lane, last: last, reported: Task { [weak self] in
            let result = await last.value
            self?.finish(lane, result)
            return result.failure
        })
    }

    /// Waits until the mod's last run, if it is on its way out, is gone. What its `unregister` failed with.
    @discardableResult
    private func ended(_ id: ModID) async -> ModFailure? {
        await endings[id]?.reported.value
    }

    /// Says what a mod said on its way out: its `unregister` may show a message, and may fail. Once.
    private func finish(_ lane: ModLane, _ result: ModCallResult) {
        guard endings[lane.id]?.lane === lane else { return }
        endings[lane.id] = nil
        for said in result.said { relay(said, from: lane.id) }
        if let failure = result.failure { report(failure, for: lane.id) }
    }

    /// Takes what the mod drew off the screen.
    private func clearScreen(of id: ModID) {
        keptOnScreen.remove(id)
        drawn[id] = nil
        webSurfaces[id] = nil
        publishSurfaces()
    }

    // MARK: - Failing loud

    /// Turns a mod off with its error: kept for Settings, logged, and shown as a toast (unless `toast` is
    /// false: see `load`).
    private func fail(_ id: ModID, _ failure: ModFailure, toast: Bool = true) {
        end(id, callingUnregister: false)
        entries[id]?.state = .error
        entries[id]?.lastError = failure
        report(failure, for: id, toast: toast)
        publish()
    }

    /// A failure is never held back by the limit on messages: a mod that has failed is off, so it cannot
    /// repeat itself.
    private func report(_ failure: ModFailure, for id: ModID, toast: Bool = true) {
        let text = failure.described(mod: id.name)
        configuration.logFailure(text)
        if toast { configuration.toast(ModToast(mod: id.name, text: text, tone: .error)) }
    }

    private func relay(_ said: ModCallResult.Said, from id: ModID) {
        switch said {
        case .toast(let toast): relay(toast, from: id)
        case .sound(let name): relay(sound: name, from: id)
        case .postProblem(let failure): reportPost(failure, for: id)
        }
    }

    /// A message a mod raised itself, if it has not raised too many lately. The ones held back are logged.
    private func relay(_ toast: ModToast, from id: ModID) {
        guard toastLimiter.allows(id.id, at: configuration.uptime()) else {
            NSLog("[linkC] mod %@: message held back (more than 3 in 10 seconds): %@", id.name, toast.text)
            return
        }
        configuration.toast(toast)
    }

    /// A sound a mod asked for, if it has not asked for too many lately. The ones held back are logged.
    private func relay(sound name: String, from id: ModID) {
        guard soundLimiter.allows(id.id, at: configuration.uptime()) else {
            configuration.log("mod \(id.name): sound held back (more than \(soundLimiter.count) in \(Int(soundLimiter.window)) seconds): \(name)")
            return
        }
        configuration.playSound(name, id)
    }

    // MARK: - Turning mods on and off

    /// The user's toggle. Off calls `unregister` and drops the mod; on loads it again (a repo mod that is
    /// declined stays so: its button is "trust").
    public func setEnabled(_ id: ModID, _ enabled: Bool) async {
        guard let candidate = entries[id]?.candidate, requireWorkingControls(for: "turn \(id.name) \(enabled ? "on" : "off")") else { return }
        configuration.trust.setTurnedOff(!enabled, id)
        if enabled {
            await load(candidate)
        } else {
            end(id)
            entries[id]?.state = .off
            publish()
            if let failure = await ended(id), entries[id]?.state == .off, entries[id]?.load == nil { entries[id]?.lastError = failure }
        }
        publish()
    }

    /// Whether Settings > Mods' switches and Trust buttons can do anything: not while the saved answers
    /// they would be recorded in cannot be read.
    public var controlsWork: Bool { trustProblem == nil }

    /// True when the controls work. Otherwise says so, loudly, and returns false: a switch that does nothing
    /// and says nothing is worse than no switch.
    private func requireWorkingControls(for attempt: String) -> Bool {
        guard let problem = configuration.trust.unreadable else { return true }
        let text = "that did nothing: mods are off: \(problem)"
        NSLog("[linkC] could not %@: %@", attempt, text)
        configuration.toast(ModToast(mod: nil, text: text, tone: .error))
        return false
    }

    /// The user trusts a declined repo mod, in Settings > Mods.
    public func trust(_ id: ModID) async {
        guard let project = id.scope.project, let candidate = entries[id]?.candidate,
              requireWorkingControls(for: "trust \(id.name)") else { return }
        let snapshot: ModCodeSnapshot
        let manifest: ModManifest
        do {
            snapshot = try ModCodeSnapshot.take(of: candidate.folder)
            guard let data = snapshot.files[ModManifest.fileName] else {
                throw ModFailure(message: "mod.json not found", file: ModManifest.fileName)
            }
            manifest = try ModManifest.parse(data, folderName: id.name)
            if manifest.permissions.contains(.theme) {
                throw ModFailure(message: #"permission "theme" is for user mods only"#, file: ModManifest.fileName)
            }
        } catch {
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"), toast: false)
            return
        }
        let programs: Programs
        do {
            programs = try await self.programs(for: manifest)
        } catch {
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"), toast: false)
            return
        }
        configuration.trust.record(.trusted, for: manifest, codeHash: snapshot.hash, in: project, pinning: programs.commands)
        configuration.trust.setTurnedOff(false, id)
        await load(candidate, snapshot: snapshot)
        publish()
    }

    /// Sets the unreadable trust answers aside (kept under a new name) and loads the mods with no answers:
    /// repo mods ask again, and every mod is on.
    public func resetTrustData() async throws {
        try configuration.trust.setAsideUnreadable()
        for id in Array(entries.keys) { end(id) }
        entries = [:]
        reportedTrustProblem = nil
        await sync()
    }

    // MARK: - Events and commands

    /// The slowest a handler or command may be before the host says so in the log. linkC does not wait for it, but the
    /// mod's own clicks and drawing do.
    static let slowThreshold = Duration.milliseconds(50)

    /// The most events one mod may have waiting. A mod that is slow, or a flood of events, costs the oldest
    /// ones, not memory.
    static let eventQueueLimit = 256

    /// Hands `event` to the mods that may hear it and have a handler for it: it waits in each one's lane, and the mod
    /// is called with one at a time. A session changing state, or a hook arriving, never waits for a mod's handler.
    public func post(_ event: ModEvent) {
        for (id, entry) in entries {
            guard let lane = entry.lane, hears(lane, event) else { continue }
            if lane.add(event, limit: Self.eventQueueLimit) {
                configuration.log("mod \(id.name): more than \(Self.eventQueueLimit) events were waiting; the oldest are dropped")
            }
            pump(lane)
        }
    }

    /// Whether the mod may hear `event` (a repo mod only its own project's) and has a handler for it. While it starts
    /// that is not known yet, and the event is kept for it.
    private func hears(_ lane: ModLane, _ event: ModEvent) -> Bool {
        if let project = lane.id.scope.project, project != event.project, project != event.home { return false }
        return lane.phase == .starting || lane.registered.events.contains(event.name)
    }

    // MARK: - Calling a mod

    /// Whether `lane` is still the mod it was: false once the mod was turned off, reloaded, or failed.
    private func isRunning(_ lane: ModLane) -> Bool { entries[lane.id]?.lane === lane }

    /// Makes the calls that wait in `lane`, one after another. Each mod has a task of its own for it, so none waits for
    /// another. A mod that is starting is left alone: `start` makes its first calls, and then pumps.
    private func pump(_ lane: ModLane) {
        guard lane.phase == .on, lane.pump == nil, lane.hasWork else { return }
        lane.pump = Task { [weak self] in
            while let self, self.isRunning(lane), let call = lane.next() { await self.make(call, in: lane) }
            lane.pump = nil
        }
    }

    /// Makes one call into a mod and applies what it came to. False when the mod does not run after it: it failed or
    /// took too long, which turns it off, or it was turned off meanwhile, and then the call has no effect.
    @discardableResult
    private func make(_ call: ModCall, in lane: ModLane) async -> Bool {
        let id = lane.id
        let result = await lane.run(call)
        guard isRunning(lane) else { return false }
        if let what = call.timedAs, result.took > Self.slowThreshold {
            let milliseconds = Int((result.took / .milliseconds(1)).rounded())
            configuration.log("mod \(id.name): \(what) took \(milliseconds) ms (a handler over 50 ms holds up the mod's own clicks and drawing)")
        }
        if let registered = result.registered {
            lane.registered = registered
            publishThemes()
            publishSessionLabels()
            if entries[id]?.state == .on { addCanvasPage(of: lane) }
        }
        if let media = result.webMedia {
            lane.webMedia = media
            for surface in webSurfaces[id] ?? [] { surface.web?.page.media = media }
        }
        if let json = result.webData {
            lane.webData = json
            for surface in webSurfaces[id] ?? [] { surface.web?.page.publish(json) }
        }
        if let surfaces = result.surfaces {
            drawn[id] = surfaces
            publishSurfaces()
        }
        if result.needsRender { lane.addRender() }
        lane.add(posts: result.posts)
        if result.clickMissed { configuration.log("mod \(id.name): a click on an element that has been drawn over was ignored") }
        for said in result.said {
            relay(said, from: id)
            // Showing a message is linkC's own code: it may have turned the mod off.
            guard isRunning(lane) else { return false }
        }
        if result.unsaid > 0 { configuration.log("mod \(id.name): \(result.unsaid) more messages or sounds in one call were held back") }
        if let failure = result.failure {
            fail(id, failure)
            return false
        }
        return true
    }

    /// Waits until no mod has anything left to do, and none is on its way out. For tests.
    func idle() async {
        while true {
            if let ending = endings.values.first {
                _ = await ending.reported.value
            } else if let pump = entries.values.lazy.compactMap({ $0.lane?.pump }).first {
                await pump.value
            } else {
                return
            }
        }
    }

    /// The commands on offer in `project`: every user mod's, and the repo mods' of that project. By title.
    public func commands(for project: String?) -> [ModCommandInfo] {
        let canonical = project.map(ProjectPath.canonical)
        return orderedIDs
            .compactMap { id -> [ModCommandInfo]? in
                guard let entry = entries[id], entry.state == .on, let lane = entry.lane else { return nil }
                if let owner = id.scope.project, owner != canonical { return nil }
                return lane.registered.commands
            }
            .flatMap { $0 }
            .sorted { ($0.title.lowercased(), $0.mod.id, $0.id) < ($1.title.lowercased(), $1.mod.id, $1.id) }
    }

    /// The command whose shortcut is this key press, among those on offer in `project`.
    public func command(forKeyCode keyCode: UInt16, modifiers: NSEvent.ModifierFlags, project: String?) -> ModCommandInfo? {
        commands(for: project).first { $0.shortcut?.matches(modifiers: modifiers, keyCode: keyCode) == true }
    }

    /// Runs a command, as soon as the mod is done with what it is doing. A command that fails or runs too long turns
    /// its mod off.
    public func run(_ command: ModCommandInfo) {
        guard let lane = entries[command.mod]?.lane else { return }
        lane.add(command: command.id)
        pump(lane)
    }

    private var orderedIDs: [ModID] {
        entries.values.map(\.candidate).sorted(by: Self.loadsBefore).map(\.id)
    }

    // MARK: - Surfaces

    /// What the mods draw in `kind` while `project` is selected: a user mod's always, a repo mod's only for
    /// its own project.
    public func surfaces(_ kind: ModSurface.Kind, project: String?) -> [ModSurface] {
        surfaces.filter { $0.kind == kind && $0.shows(in: project) }
    }

    /// The mods' inspector sections that have something to show: one whose render gives nothing takes no room.
    public func inspectorSections(project: String?) -> [ModSurface] {
        surfaces(.inspector, project: project).filter { !$0.elements.isEmpty }
    }

    /// The tabs a tab strip lists. A mod with a line in the top bar is opened from there, so its tabs are listed only
    /// while they are among `open`, the ids of the tabs that show.
    public func listedTabs(project: String?, open: Set<String>) -> [ModSurface] {
        let lined = Set(surfaces(.topBar, project: project).map(\.mod))
        return surfaces(.tab, project: project).filter { !lined.contains($0.mod) || open.contains($0.id) }
    }

    /// The tab that a click on `line`, a mod's line in the top bar, opens: its mod's first.
    public func tab(besideLine line: ModSurface, project: String?) -> ModSurface? {
        surfaces(.tab, project: project).first { $0.mod == line.mod }
    }

    /// Runs what a click on an element of `surface` asked for, as soon as the mod is done with what it is doing. A click
    /// on an element that has been drawn over since is noted in the log. A click that fails or runs too long turns the
    /// mod off.
    public func perform(_ action: ModActionID, in surface: ModSurface) {
        guard let lane = entries[surface.mod]?.lane else { return }
        lane.add(click: action)
        pump(lane)
    }

    /// The mod's page in one place. Each place loads the page for itself: one web view can't be in two.
    private func webSurface(_ kind: ModSurface.Kind, title: String, files: [String: Data], of lane: ModLane) -> ModSurface {
        let page = ModWebPage(json: lane.webData, media: lane.webMedia)
        return ModSurface(mod: lane.id, kind: kind, surfaceID: "__web__", title: title, elements: [], web: ModWebContent(files: files, page: page))
    }

    /// Shows the page in the canvas too, once the mod has asked for it with `$.canvas.web`.
    private func addCanvasPage(of lane: ModLane) {
        guard let title = lane.registered.canvasPage, let shown = webSurfaces[lane.id], let files = shown.first?.web?.files,
              !shown.contains(where: { $0.kind == .canvas }) else { return }
        webSurfaces[lane.id] = shown + [webSurface(.canvas, title: title, files: files, of: lane)]
        publishSurfaces()
    }

    private func publishSurfaces() {
        let list = orderedIDs.flatMap { id -> [ModSurface] in
            guard entries[id]?.state == .on || keptOnScreen.contains(id) else { return [] }
            return (webSurfaces[id] ?? []) + (drawn[id] ?? [])
        }
        if list != surfaces { surfaces = list }
    }

    /// The labels mods put on the session with this id, for its row in the project tree.
    public func labels(forSession id: String) -> [ModSessionLabel] { sessionLabels[id] ?? [] }

    private func publishSessionLabels() {
        var labels: [String: [ModSessionLabel]] = [:]
        for id in orderedIDs {
            guard let entry = entries[id], entry.state == .on, let lane = entry.lane else { continue }
            for (session, badge) in lane.registered.labels { labels[session, default: []].append(ModSessionLabel(mod: id, badge: badge)) }
        }
        if labels != sessionLabels { sessionLabels = labels }
    }

    private func publishThemes() {
        let list = entries.values
            .flatMap { entry -> [ModTheme] in entry.state == .on ? entry.lane?.registered.themes ?? [] : [] }
            .sorted { ($0.mod.name, $0.name.lowercased(), $0.name) < ($1.mod.name, $1.name.lowercased(), $1.name) }
        if list != themes { themes = list }
    }

    // MARK: - Agent posts and sessions

    /// A post that could not be read: in the log and, within the limit on a mod's messages, on screen.
    private func reportPost(_ failure: ModFailure, for id: ModID) {
        let text = failure.described(mod: id.name)
        NSLog("[linkC] %@", text)
        guard toastLimiter.allows(id.id, at: configuration.uptime()) else { return }
        configuration.toast(ModToast(mod: id.name, text: text, tone: .error))
    }

    /// The sessions `id` may see: a user mod's every one, a repo mod's those of its own project, with the ones linkC
    /// started for it in a git worktree.
    private func sessions(visibleTo id: ModID) -> [ModSessionSnapshot] {
        let all = configuration.sessions()
        guard let project = id.scope.project else { return all }
        let mine = all.filter { ProjectPath.canonical($0.project) == project || $0.homeProject == project }
        let ids = Set(mine.map(\.id))
        return mine.map { $0.scoped(to: ids) }
    }

    private func send(_ text: String, toSession session: String, from id: ModID) throws {
        let place = id.scope.project == nil ? "" : " in this project"
        guard let found = sessions(visibleTo: id).first(where: { $0.id == session }) else {
            throw ModAPIError(message: #"$.session.send: no session "\#(session)"\#(place)"#)
        }
        guard found.state != .ended else { throw ModAPIError(message: #"$.session.send: session "\#(session)" has ended"#) }
        try configuration.sendToSession(session, text, id)
    }

    // MARK: - Hot reload

    /// Watches the user mods folder and each project's mods folder. A project that has no `.linkc/mods` yet
    /// has its own folder watched for one to appear, so the first mod in a project is seen. A change waits
    /// out `reloadDelay` after the last one, then looks at every folder again.
    private func rewatch() {
        var wanted: [(url: URL, filter: ModWatchFilter)] = []
        let fileManager = FileManager.default
        if fileManager.fileExists(atPath: configuration.userModsDirectory.path) {
            wanted.append((configuration.userModsDirectory, .mods(in: configuration.userModsDirectory)))
        }
        for project in projects {
            let directory = ModLoader.repoModsDirectory(of: project)
            if fileManager.fileExists(atPath: directory.path) {
                wanted.append((directory, .mods(in: directory)))
            } else if fileManager.fileExists(atPath: project) {
                let root = URL(fileURLWithPath: project)
                wanted.append((root, .projectRoot(root)))
            }
        }
        let wantedPaths = Set(wanted.map(\.url.path))
        for (path, watcher) in watchers where !wantedPaths.contains(path) {
            watcher.stop()
            watchers[path] = nil
        }
        unwatchable.formIntersection(wantedPaths)
        for (root, filter) in wanted where watchers[root.path] == nil && !unwatchable.contains(root.path) {
            do {
                watchers[root.path] = try configuration.watch(root, filter) { [weak self] in
                    Task { @MainActor in self?.filesChanged() }
                }
            } catch {
                unwatchable.insert(root.path)
                let message = "mods: hot reload is off for \(root.path): \((error as? ModFailure)?.message ?? error.localizedDescription)"
                NSLog("[linkC] %@", message)
                configuration.toast(ModToast(mod: nil, text: message, tone: .error))
            }
        }
    }

    private func filesChanged() {
        pendingSync?.cancel()
        let clock = configuration.clock
        let delay = configuration.reloadDelay
        pendingSync = Task { [weak self] in
            do { try await clock.sleep(for: delay) } catch { return }
            await self?.sync()
        }
    }

    /// Looks at every folder again without waiting for a file change to say so: in the pass running now, or in
    /// one after the delay.
    private func rescanSoon() {
        if syncing { syncRequested = true } else { filesChanged() }
    }

    /// How long `stop` waits for the mods.
    static let stopLimit: TimeInterval = 2

    /// Ends every mod, calling `unregister`, and stops watching. linkC is quitting, so this waits, up to `stopLimit`,
    /// until each mod has ended: the one time the main thread waits for a mod.
    public func stop() {
        hasStopped = true
        pendingSync?.cancel()
        pendingSync = nil
        for watcher in watchers.values { watcher.stop() }
        watchers = [:]
        for id in Array(entries.keys) { end(id) }
        entries = [:]
        let leaving = endings
        let results = OSAllocatedUnfairLock<[ModID: ModCallResult]>(initialState: [:])
        for (id, ending) in leaving {
            Task.detached(priority: .userInitiated) { [gate] in
                let result = await ending.last.value
                results.withLock { $0[id] = result }
                gate.ring()
            }
        }
        let allEnded = leaving.isEmpty || gate.serve(for: Self.stopLimit) { results.withLock { $0.count } == leaving.count }
        let ended = results.withLock { $0 }
        for (id, ending) in leaving {
            if let result = ended[id] {
                finish(ending.lane, result)
            } else {
                configuration.logFailure("mod \(id.name): did not stop within \(Int(Self.stopLimit)) seconds")
            }
        }
        if !allEnded { endings = [:] }
        publish()
    }

    // MARK: - Published state

    private func publish() {
        publishSurfaces()
        publishThemes()
        publishSessionLabels()
        if trustProblem != configuration.trust.unreadable { trustProblem = configuration.trust.unreadable }
        let list = orderedIDs.compactMap { id -> ModStatus? in
            guard let entry = entries[id] else { return nil }
            let manifest = try? entry.candidate.manifest.get()
            return ModStatus(
                id: id, state: entry.state, lastError: entry.lastError?.described(mod: id.name),
                version: manifest?.version, description: manifest?.description, permissions: manifest?.permissions ?? [],
                folder: entry.candidate.folder, note: entry.state == .declined ? entry.note : nil)
        }
        // A scan that found nothing new must not wake everything that watches the list.
        if list != mods { mods = list }
        publishToAgents(list)
    }

    /// Tells `linkc-mcp`, which cannot see this host, which mods run: it reads the list on every post. A list
    /// that cannot be written is said once, in the strip, and tried again on the next change.
    private func publishToAgents(_ list: [ModStatus]) {
        let entries = ModPublication.entries(for: list)
        guard entries != published else { return }
        do {
            try ModPublication.write(entries, to: configuration.posts)
            published = entries
            reportedPublishProblem = nil
        } catch {
            let message = "mods: agents cannot be told which mods run: \(error.localizedDescription)"
            guard reportedPublishProblem != message else { return }
            reportedPublishProblem = message
            NSLog("[linkC] %@", message)
            configuration.toast(ModToast(mod: nil, text: message, tone: .error))
        }
    }
}
