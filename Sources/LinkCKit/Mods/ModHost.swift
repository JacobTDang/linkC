import AppKit
import Foundation
import Observation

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
/// `JSContext` of its own in one `JSVirtualMachine`, hands them events, runs their commands, reloads them
/// when their files change, and turns off, loudly, any that fail or run too long.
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
        var discover: (_ userMods: URL, _ projects: [String]) -> [ModCandidate] = { ModLoader.discover(userMods: $0, projects: $1) }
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
        var runtime: ModRuntime?
        var lastError: ModFailure?
        /// `ModStatus.note`.
        var note: String?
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
    @ObservationIgnored private let machine: ModMachine
    @ObservationIgnored private let capabilities: [any ModCapability]
    @ObservationIgnored private var entries: [ModID: Entry] = [:]
    @ObservationIgnored private var projects: [String] = []
    @ObservationIgnored private var watchers: [String: any ModFolderWatching] = [:]
    @ObservationIgnored private var unwatchable: Set<String> = []
    /// What each mod's surfaces last drew, for the mods that are on.
    @ObservationIgnored private var drawn: [ModID: [ModSurface]] = [:]
    @ObservationIgnored private var webTabs: [ModID: ModSurface] = [:]
    @ObservationIgnored private var renderQueue: Set<ModID> = []
    /// The task drawing the mods that asked to be drawn again, while there is one: tests wait on it.
    @ObservationIgnored private(set) var pendingRender: Task<Void, Never>?
    @ObservationIgnored private var queues: [ModID: [ModEvent]] = [:]
    /// Mods whose queue overflowed and has not emptied since: one note in the log each.
    @ObservationIgnored private var overflowing: Set<ModID> = []
    /// The task emptying the event queue, while there is something in it: tests wait on it.
    @ObservationIgnored private(set) var pendingDelivery: Task<Void, Never>?
    @ObservationIgnored private var reportedTrustProblem: String?
    /// What `mods.json` last said, for the writes that would say the same again.
    @ObservationIgnored private var published: [PublishedMod]?
    @ObservationIgnored private var reportedPublishProblem: String?
    @ObservationIgnored private var toastLimiter = ModToastLimiter()
    /// Sounds are held to the same rate as messages, in an allowance of their own.
    @ObservationIgnored private var soundLimiter = ModToastLimiter()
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
        machine = try ModMachine(timeLimit: configuration.timeLimit)
        capabilities = [
            ToastCapability(), StoreCapability(), WebDataCapability(), EventsCapability(), CommandCapability(), SurfacesCapability(), UICapability(), FSCapability(),
            DataCapability(), SessionCapability(), ThemeCapability(), SoundCapability(),
            OpenCapability(), HTTPCapability(), ExecCapability(),
        ]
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
            let found = configuration.discover(configuration.userModsDirectory, projects)
            let foundIDs = Set(found.map(\.id))
            if let problem = configuration.trust.unreadable {
                holdAll(found, because: problem)
                rewatch()
                publish()
                continue
            }
            for id in entries.keys where !foundIDs.contains(id) {
                teardown(id)
                entries[id] = nil
            }
            for candidate in found.sorted(by: Self.loadsBefore) {
                if let entry = entries[candidate.id], entry.candidate.fingerprint == candidate.fingerprint { continue }
                await load(candidate, afterEnding: teardown(candidate.id))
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
            teardown(id)
            entries[id] = nil
        }
        for candidate in found {
            teardown(candidate.id)
            entries[candidate.id] = Entry(candidate: candidate, state: .off, runtime: nil, lastError: failure, note: nil)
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
    /// `ending` is what the mod's last run said on its way out, kept as its last error.
    private func load(_ candidate: ModCandidate, snapshot taken: ModCodeSnapshot? = nil, afterEnding ending: ModFailure? = nil) async {
        let id = candidate.id
        entries[id] = Entry(candidate: candidate, state: .off, runtime: nil, lastError: ending, note: nil)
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
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"), toast: id.scope.project == nil)
            return
        }
        if let project = id.scope.project {
            guard await isTrusted(id, manifest: manifest, code: snapshot, programs: programs, in: project) else { return }
        }
        // The trust prompt and program resolution suspend. The user may have turned the mod off or
        // removed its project while either was in progress.
        guard !configuration.trust.isTurnedOff(id),
              id.scope.project.map({ projects.contains($0) }) ?? true,
              entries[id]?.candidate.fingerprint == candidate.fingerprint else { return }
        start(id, manifest: manifest, code: snapshot, programs: programs)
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

    /// Builds a mod's runtime and runs its `register`. A failure turns the mod off.
    private func start(_ id: ModID, manifest: ModManifest, code: ModCodeSnapshot, programs: Programs) {
        guard let candidate = entries[id]?.candidate else { return }
        toastLimiter.forget(id.id)
        soundLimiter.forget(id.id)
        /// The runtime its own sinks name: made before it, filled in after.
        final class Made { weak var runtime: ModRuntime? }
        let made = Made()
        let runtime = ModRuntime(
            id: id, manifest: manifest, folder: candidate.folder, snapshot: code, machine: machine, transformer: configuration.transformer,
            store: ModStore(file: ModStore.file(in: configuration.storeDirectory, for: id)),
            postFolder: configuration.posts.folder(for: id),
            connectors: configuration.connectors, commands: programs.commands, execPath: programs.path,
            sinks: .init(
                toast: { [weak self] in self?.relay($0, from: id) },
                sound: { [weak self] in self?.relay(sound: $0, from: id) },
                shortcutOwner: { [weak self] in self?.owner(of: $0) },
                refresh: { [weak self] in self?.requestRender(id) },
                webData: { [weak self] value in self?.updateWebData(id, value) },
                webMedia: { [weak self] value in self?.updateWebMedia(id, value) },
                watch: { [weak self] folder, token in
                    guard let self else { throw ModFailure(message: "linkC is shutting down") }
                    return try self.configuration.watch(folder, .inside(folder)) { [weak self] in
                        Task { @MainActor in self?.watched(id, token) }
                    }
                },
                watchPosts: { [weak self] folder in
                    guard let self else { throw ModFailure(message: "linkC is shutting down") }
                    return try self.configuration.watch(folder, .inside(folder)) { [weak self] in
                        Task { @MainActor in self?.postsChanged(id) }
                    }
                },
                postProblem: { [weak self] in self?.reportPost($0, for: id) },
                sessions: { [weak self] in self?.sessions(visibleTo: id) ?? [] },
                sendToSession: { [weak self] session, text in
                    guard let self else { throw ModFailure(message: "linkC is shutting down") }
                    try self.send(text, toSession: session, from: id)
                },
                themesChanged: { [weak self] in self?.publishThemes() },
                labelsChanged: { [weak self] in self?.publishSessionLabels() },
                failedLater: { [weak self] failure in
                    // Not in the middle of whatever JavaScriptCore was doing when it said so.
                    Task { @MainActor in self?.failLater(id, runtime: made.runtime, failure) }
                },
                settled: { [weak self] token in self?.settle(id, runtime: made.runtime, token) }))
        made.runtime = runtime
        do {
            try runtime.start(capabilities: capabilities)
        } catch {
            runtime.dispose()
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"))
            return
        }
        entries[id]?.runtime = runtime
        entries[id]?.state = .on
        if manifest.permissions.contains(.web) {
            let files = code.files.filter { $0.key.hasPrefix("web/") }
            webTabs[id] = ModSurface(mod: id, kind: .tab, surfaceID: "__web__", title: manifest.name, elements: [], web: ModWebContent(files: files, data: runtime.webData, media: runtime.webMedia))
        }
        render(id)
        publish()
    }

    /// Who uses `shortcut`: linkC, or a mod that is on.
    private func owner(of shortcut: ModShortcut) -> String? {
        if configuration.builtInShortcuts.contains(shortcut) { return "linkC" }
        for entry in entries.values {
            if let runtime = entry.runtime, runtime.commandInfos.contains(where: { $0.shortcut == shortcut }) {
                return "mod \(runtime.name)"
            }
        }
        return nil
    }

    /// Ends a mod that is running: its `unregister` is called (a mod that failed is not called again), then
    /// every registration and its context are dropped. An `unregister` that throws is reported and
    /// returned, and the teardown goes on.
    @discardableResult
    private func teardown(_ id: ModID) -> ModFailure? {
        guard let runtime = entries[id]?.runtime else { return nil }
        var failure: ModFailure?
        do {
            try runtime.unregister()
        } catch {
            let found = error as? ModFailure ?? ModFailure(message: "\(error)")
            report(found, for: id)
            failure = found
        }
        runtime.dispose()
        entries[id]?.runtime = nil
        drawn[id] = nil
        webTabs[id] = nil
        publishSurfaces()
        return failure
    }

    // MARK: - Failing loud

    /// Turns a mod off with its error: kept for Settings, logged, and shown as a toast (unless `toast` is
    /// false: see `load`).
    private func fail(_ id: ModID, _ failure: ModFailure, toast: Bool = true) {
        entries[id]?.runtime?.dispose()
        entries[id]?.runtime = nil
        drawn[id] = nil
        webTabs[id] = nil
        entries[id]?.state = .error
        entries[id]?.lastError = failure
        report(failure, for: id, toast: toast)
        publish()
    }

    /// A `$.http.fetch` or `$.exec` finished: its promise settles in the mod. Callbacks that throw, run too long or
    /// leave a rejection uncaught turn the mod off.
    private func settle(_ id: ModID, runtime: ModRuntime?, _ token: Int) {
        guard let runtime, let entry = entries[id], entry.state == .on, entry.runtime === runtime else { return }
        do {
            try timed(id, "a promise callback") { try runtime.settle(token) }
        } catch {
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"))
        }
    }

    /// A failure the runtime saw outside any call into the mod: it turns the mod off, if that runtime is still
    /// the one running.
    private func failLater(_ id: ModID, runtime: ModRuntime?, _ failure: ModFailure) {
        guard let runtime, entries[id]?.runtime === runtime else { return }
        fail(id, failure)
    }

    /// A failure is never held back by the limit on messages: a mod that has failed is off, so it cannot
    /// repeat itself.
    private func report(_ failure: ModFailure, for id: ModID, toast: Bool = true) {
        let text = failure.described(mod: id.name)
        configuration.logFailure(text)
        if toast { configuration.toast(ModToast(mod: id.name, text: text, tone: .error)) }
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
        let ending = teardown(id)
        if enabled {
            await load(candidate, afterEnding: ending)
        } else {
            let kept = ending ?? entries[id]?.lastError
            entries[id]?.state = .off
            entries[id]?.lastError = kept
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
        await load(candidate, snapshot: snapshot, afterEnding: teardown(id))
        publish()
    }

    /// Sets the unreadable trust answers aside (kept under a new name) and loads the mods with no answers:
    /// repo mods ask again, and every mod is on.
    public func resetTrustData() async throws {
        try configuration.trust.setAsideUnreadable()
        for id in Array(entries.keys) { teardown(id) }
        entries = [:]
        reportedTrustProblem = nil
        await sync()
    }

    // MARK: - Events and commands

    /// The slowest a handler or command may be before the host says so in the log. Each runs on the main
    /// thread, so linkC waits for it.
    static let slowThreshold = Duration.milliseconds(50)

    /// The most events one mod may have waiting. A mod that is slow, or a flood of events, costs the oldest
    /// ones, not memory.
    static let eventQueueLimit = 256

    /// Hands `event` to the mods, after the caller's own work is done: it waits in a queue of each mod that
    /// may hear it and has a handler for it, and a task on the main actor empties them, one event at a time
    /// per mod. A session changing state, or a hook arriving, never waits for a mod's handler, and a handler
    /// cannot be called while another call into its mod is still running.
    public func post(_ event: ModEvent) {
        for id in orderedIDs where hears(id, event) {
            var waiting = queues[id] ?? []
            if waiting.count >= Self.eventQueueLimit {
                waiting.removeFirst()
                // One note for a burst, not one for each event dropped.
                if overflowing.insert(id).inserted {
                    configuration.log("mod \(id.name): more than \(Self.eventQueueLimit) events were waiting; the oldest are dropped")
                }
            }
            waiting.append(event)
            queues[id] = waiting
        }
        guard pendingDelivery == nil, !queues.isEmpty else { return }
        pendingDelivery = Task { [weak self] in await self?.drain() }
    }

    /// Whether `id` is on, may hear `event` (a repo mod only its own project's) and has a handler for it.
    private func hears(_ id: ModID, _ event: ModEvent) -> Bool {
        guard let entry = entries[id], entry.state == .on, let runtime = entry.runtime else { return false }
        if let project = id.scope.project, project != event.project { return false }
        return runtime.listens(to: event.name)
    }

    /// Each round gives every mod with something waiting its oldest event, so a slow mod's backlog does not
    /// hold the others up.
    private func drain() async {
        while !queues.isEmpty {
            for id in orderedIDs {
                guard var waiting = queues[id], !waiting.isEmpty else { continue }
                let event = waiting.removeFirst()
                if waiting.isEmpty {
                    queues[id] = nil
                    overflowing.remove(id)
                } else {
                    queues[id] = waiting
                }
                deliver(event, to: id)
                // Whatever else is waiting for the main actor goes between two handlers.
                await Task.yield()
            }
            // A mod that was removed or turned off while events waited for it has nothing left to run.
            for id in Array(queues.keys) where entries[id]?.state != .on {
                queues[id] = nil
                overflowing.remove(id)
            }
        }
        pendingDelivery = nil
    }

    /// Hands `event` to every mod that may hear it, now: a user mod hears all, a repo mod only its own
    /// project's. A mod whose handler fails or runs too long is turned off, and the rest still hear it.
    func deliver(_ event: ModEvent) {
        for id in orderedIDs { deliver(event, to: id) }
    }

    private func deliver(_ event: ModEvent, to id: ModID) {
        guard let entry = entries[id], entry.state == .on, let runtime = entry.runtime else { return }
        if let project = id.scope.project, project != event.project { return }
        do {
            try timed(id, "a \(event.name.rawValue) handler") { try runtime.dispatch(event) }
        } catch {
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"))
        }
    }

    /// Runs `body`, and notes it in the log when it took long enough to be felt.
    private func timed(_ id: ModID, _ what: String, _ body: () throws -> Void) rethrows {
        let clock = ContinuousClock()
        let started = clock.now
        defer {
            let took = started.duration(to: clock.now)
            if took > Self.slowThreshold {
                let milliseconds = Int((Double(took.components.seconds) * 1000 + Double(took.components.attoseconds) / 1e15).rounded())
                configuration.log("mod \(id.name): \(what) took \(milliseconds) ms (a handler over 50 ms slows linkC down)")
            }
        }
        try body()
    }

    /// The commands on offer in `project`: every user mod's, and the repo mods' of that project. By title.
    public func commands(for project: String?) -> [ModCommandInfo] {
        let canonical = project.map(ProjectPath.canonical)
        return orderedIDs
            .compactMap { id -> [ModCommandInfo]? in
                guard let entry = entries[id], entry.state == .on, let runtime = entry.runtime else { return nil }
                if let owner = id.scope.project, owner != canonical { return nil }
                return runtime.commandInfos
            }
            .flatMap { $0 }
            .sorted { ($0.title.lowercased(), $0.mod.id, $0.id) < ($1.title.lowercased(), $1.mod.id, $1.id) }
    }

    /// The command whose shortcut is this key press, among those on offer in `project`.
    public func command(forKeyCode keyCode: UInt16, modifiers: NSEvent.ModifierFlags, project: String?) -> ModCommandInfo? {
        commands(for: project).first { $0.shortcut?.matches(modifiers: modifiers, keyCode: keyCode) == true }
    }

    /// Runs a command. A command that fails or runs too long turns its mod off.
    public func run(_ command: ModCommandInfo) {
        guard let entry = entries[command.mod], entry.state == .on, let runtime = entry.runtime else { return }
        do {
            try timed(command.mod, "the command \(command.id)") { try runtime.runCommand(command.id) }
        } catch {
            fail(command.mod, error as? ModFailure ?? ModFailure(message: "\(error)"))
        }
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

    /// A mod asked to be drawn again. Drawing waits until the call it asked in has ended, and a mod that
    /// asks twice is drawn once.
    private func requestRender(_ id: ModID) {
        renderQueue.insert(id)
        guard pendingRender == nil else { return }
        pendingRender = Task { [weak self] in
            while let self, let next = self.renderQueue.popFirst() {
                self.render(next)
                await Task.yield()
            }
            self?.pendingRender = nil
        }
    }

    /// Runs the mod's renders and publishes what they drew. A render that fails turns the mod off.
    private func render(_ id: ModID) {
        renderQueue.remove(id)
        guard let entry = entries[id], entry.state == .on, let runtime = entry.runtime, runtime.hasSurfaces else { return }
        do {
            var result: [ModSurface] = []
            try timed(id, "a render") { result = try runtime.renderSurfaces() }
            drawn[id] = result
            publishSurfaces()
        } catch {
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"))
        }
    }

    /// Runs what a click on an element of `surface` asked for. A click on an element that has been drawn over
    /// since is noted in the log. A click that fails or runs too long turns the mod off.
    public func perform(_ action: ModActionID, in surface: ModSurface) {
        guard let entry = entries[surface.mod], entry.state == .on, let runtime = entry.runtime else { return }
        do {
            var found = true
            try timed(surface.mod, "a click") { found = try runtime.perform(action) }
            if !found { configuration.log("mod \(surface.mod.name): a click on an element that has been drawn over was ignored") }
        } catch {
            fail(surface.mod, error as? ModFailure ?? ModFailure(message: "\(error)"))
        }
    }

    /// A folder a mod watches changed: its handler runs. One that fails or runs too long turns the mod off.
    private func watched(_ id: ModID, _ token: Int) {
        guard let entry = entries[id], entry.state == .on, let runtime = entry.runtime else { return }
        do {
            try timed(id, "a $.fs.watch handler") { try runtime.runWatch(token) }
        } catch {
            fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"))
        }
    }

    private func publishSurfaces() {
        let list = orderedIDs.flatMap { id -> [ModSurface] in entries[id]?.state == .on ? ([webTabs[id]].compactMap { $0 } + (drawn[id] ?? [])) : [] }
        if list != surfaces { surfaces = list }
    }

    private func updateWebData(_ id: ModID, _ data: JSONValue) {
        guard let surface = webTabs[id], let web = surface.web else { return }
        webTabs[id] = ModSurface(mod: id, kind: .tab, surfaceID: surface.surfaceID, title: surface.title,
                                 elements: [], web: ModWebContent(generation: web.generation, files: web.files, data: data, media: web.media))
        publishSurfaces()
    }

    private func updateWebMedia(_ id: ModID, _ media: [String: ModWebMedia]) {
        guard let surface = webTabs[id], let web = surface.web else { return }
        webTabs[id] = ModSurface(mod: id, kind: .tab, surfaceID: surface.surfaceID, title: surface.title,
                                 elements: [], web: ModWebContent(generation: web.generation, files: web.files, data: web.data, media: media))
        publishSurfaces()
    }

    /// The labels mods put on the session with this id, for its row in the project tree.
    public func labels(forSession id: String) -> [ModSessionLabel] { sessionLabels[id] ?? [] }

    private func publishSessionLabels() {
        var labels: [String: [ModSessionLabel]] = [:]
        for id in orderedIDs {
            guard let entry = entries[id], entry.state == .on, let runtime = entry.runtime else { continue }
            for (session, badge) in runtime.labels { labels[session, default: []].append(ModSessionLabel(mod: id, badge: badge)) }
        }
        if labels != sessionLabels { sessionLabels = labels }
    }

    private func publishThemes() {
        let list = entries.values
            .flatMap { entry -> [ModTheme] in entry.state == .on ? entry.runtime?.themes ?? [] : [] }
            .sorted { ($0.mod.name, $0.name.lowercased(), $0.name) < ($1.mod.name, $1.name.lowercased(), $1.name) }
        if list != themes { themes = list }
    }

    // MARK: - Agent posts and sessions

    /// Something arrived in a mod's post folder: each new post goes to its handlers, one at a time. A handler
    /// that fails or runs too long turns the mod off, as an event handler does.
    private func postsChanged(_ id: ModID) {
        guard let entry = entries[id], entry.state == .on, let runtime = entry.runtime else { return }
        for post in runtime.newPosts() {
            guard entries[id]?.state == .on, entries[id]?.runtime === runtime else { return }
            do {
                try timed(id, "a $.data handler") { try runtime.dispatch(post: post) }
            } catch {
                fail(id, error as? ModFailure ?? ModFailure(message: "\(error)"))
                return
            }
        }
    }

    /// A post that could not be read: in the log and, within the limit on a mod's messages, on screen.
    private func reportPost(_ failure: ModFailure, for id: ModID) {
        let text = failure.described(mod: id.name)
        NSLog("[linkC] %@", text)
        guard toastLimiter.allows(id.id, at: configuration.uptime()) else { return }
        configuration.toast(ModToast(mod: id.name, text: text, tone: .error))
    }

    /// The sessions `id` may see: a user mod's every one, a repo mod's those of its own project.
    private func sessions(visibleTo id: ModID) -> [ModSessionSnapshot] {
        let all = configuration.sessions()
        guard let project = id.scope.project else { return all }
        let mine = all.filter { ProjectPath.canonical($0.project) == project }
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

    /// Ends every mod, calling `unregister`, and stops watching.
    public func stop() {
        pendingSync?.cancel()
        pendingSync = nil
        pendingDelivery?.cancel()
        pendingDelivery = nil
        queues = [:]
        overflowing = []
        pendingRender?.cancel()
        pendingRender = nil
        renderQueue = []
        drawn = [:]
        for watcher in watchers.values { watcher.stop() }
        watchers = [:]
        for (id, entry) in entries {
            guard let runtime = entry.runtime else { continue }
            do { try runtime.unregister() } catch {
                report(error as? ModFailure ?? ModFailure(message: "\(error)"), for: id)
            }
            runtime.dispose()
        }
        entries = [:]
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
