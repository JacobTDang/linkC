import Foundation
import JavaScriptCore

/// A message a mod shows with `$.toast`, or that linkC shows about a mod.
public struct ModToast: Equatable, Sendable {
    /// The mod that raised it; nil for linkC's own word about mods in general.
    public let mod: String?
    public let text: String
    public let tone: ModTone

    public init(mod: String?, text: String, tone: ModTone) {
        self.mod = mod
        self.text = text
        self.tone = tone
    }
}

/// How a toast or an element reads: the tones of the spec.
public enum ModTone: String, CaseIterable, Sendable {
    case primary, secondary, tertiary, attention, error, success, working
}

/// A command a mod added with `$.command.add`.
public struct ModCommandInfo: Identifiable, Equatable, Sendable {
    public let mod: ModID
    public let id: String
    public let title: String
    public let shortcut: ModShortcut?

    public init(mod: ModID, id: String, title: String, shortcut: ModShortcut?) {
        self.mod = mod
        self.id = id
        self.title = title
        self.shortcut = shortcut
    }

    /// Unique across mods: the same command id in two mods is two commands.
    public var key: String { "\(mod.id)#\(id)" }
}

/// Everything one mod has registered: the table a reload drops, and the table later phases add to
/// (tabs, sections, widgets, themes).
struct ModRegistrations {
    struct Listener {
        let event: ModEventName
        let handler: JSValue
    }

    struct Command {
        let info: ModCommandInfo
        let run: JSValue
    }

    /// A tab, section or widget the mod added: what it draws is `render`.
    struct Surface {
        let kind: ModSurface.Kind
        let id: String
        let title: String
        let render: JSValue
    }

    /// A folder the mod watches with `$.fs.watch`.
    struct Watch {
        let token: Int
        let handler: JSValue
    }

    var listeners: [Listener] = []
    var commands: [Command] = []
    var watches: [Watch] = []
    var surfaces: [Surface] = []
    /// The title given to `$.canvas.web`.
    var canvasPage: String?
    var themes: [ModTheme] = []
    /// The functions given to `$.data.on`.
    var dataHandlers: [JSValue] = []
    /// The badges the mod put on sessions with `$.session.label`, in the order it first labelled each
    /// session: one per session.
    var labels: [(session: String, badge: ModBadge)] = []
}

/// An error a `$` call raises in the mod. Becomes a JavaScript `Error` at the call.
struct ModAPIError: Error {
    let message: String
}

/// One mod, running: its `JSContext`, its modules, its registrations and its `$`.
///
/// Every way into the mod's JavaScript (loading it, `register`, a handler, a command) goes through
/// `enter`, which starts the machine's time limit, runs the work, and turns whatever JavaScript threw into
/// a `ModFailure` that says where.
///
/// It lives on the mod's own thread, inside its `ModWorker`. What a call wants done on screen is kept in `result` for
/// the host to do when the call has ended; the few `$` calls that need an answer from the main actor wait for it
/// (`onMain`).
final class ModRuntime {
    /// What a runtime asks of the host that owns it, on the main actor.
    struct Links: Sendable {
        let gate: ModMainGate
        /// Gives `shortcut` to the mod, or says who has it already: "linkC", or "mod <name>".
        let claimShortcut: @MainActor @Sendable (ModShortcut) -> String?
        /// Starts watching `folder` for the watch with this token.
        let watch: @MainActor @Sendable (_ folder: URL, _ token: Int) throws -> Void
        /// Starts watching the mod's post folder.
        let watchPosts: @MainActor @Sendable (URL) throws -> Void
        /// The sessions this mod may see.
        let sessions: @MainActor @Sendable () -> [ModSessionSnapshot]
        /// Delivers `text` to the session with this id, which the host has checked the mod may reach.
        let sendToSession: @MainActor @Sendable (_ session: String, _ text: String) throws -> Void
        /// The mod failed outside any call into it: a promise rejected with nothing to catch it, seen after
        /// the call that rejected it had ended.
        let failedLater: @Sendable (ModFailure) -> Void
        /// How the `$.http.fetch` or `$.exec` with this token ended: the host has the runtime settle its promise.
        let ended: @Sendable (Int, Result<JSONValue, ModFailure>) -> Void
    }

    static let entryFile = "index.ts"
    /// The longest message of a failure kept, shown, or logged: a mod chooses what its errors say.
    static let messageLimit = 300
    static let fileLimit = 120
    static let toastLimit = 200
    nonisolated static let titleLimit = 80
    static let surfaceLimit = 16
    static let themeLimit = 16

    let id: ModID
    let manifest: ModManifest
    private let folder: URL
    /// The mod's code, as it was when it was hashed: every module is served from it, never from the disk.
    private let snapshot: ModCodeSnapshot
    private let machine: ModMachine
    private let transformer: ModTransformer
    private let store: ModStore
    private let links: Links
    /// Where agents' posts to this mod are written.
    private let postFolder: URL
    /// What the connectors reach.
    private let connectors: ModConnectors
    /// Each `exec` command, by the name `mod.json` gives it, with the absolute path it runs: pinned as the mod
    /// loaded, and what the trust prompt showed.
    private let commands: [String: ModPinnedProgram]
    /// The `PATH` the programs it runs get: the login shell's, when linkC read it.
    private let execPath: String?
    private(set) var context: JSContext?
    private var registrations = ModRegistrations()
    /// Set when `registrations` changed in a way the host is told of.
    private var registrationsChanged = false
    /// The call in progress, and what it has come to so far.
    private var token = ModCallToken()
    private var result = ModCallResult()
    /// How many toasts and sounds the call in progress has raised.
    private var toasts = 0
    private var sounds = 0
    /// The sessions as the call in progress saw them first: one call sees one state of them.
    private var sessionsSeen: [ModSessionSnapshot]?
    /// The files registered for the mod's web page, by the token in their URL.
    private var webMedia: [String: ModWebMedia] = [:]

    func publishWebData(_ json: String) throws {
        guard json.utf8.count <= 512 * 1024 else {
            throw ModAPIError(message: "$.web.publish: data exceeds 512 KB")
        }
        result.webData = json
    }
    private var modules: [String: JSValue] = [:]
    private var registerFunction: JSValue?
    private var unregisterFunction: JSValue?
    private var parse: JSValue?
    private var stringify: JSValue?
    private var typeOf: JSValue?
    private var flatten: JSValue?
    private var assign: JSValue?
    private var running = 0
    /// The first promise rejection nothing caught during the call in progress: it fails the call.
    private var uncaughtRejection: ModFailure?
    /// True while a render runs: a render is pure, so it may not ask to be drawn again.
    private(set) var rendering = false
    /// True while a click or a command runs: the user asked for something, so `$.open` may open it.
    private var gesture = false
    /// The functions the drawn elements hold, by `ModActionID`. The ids never repeat, so a click on an
    /// element that has since been drawn over finds nothing instead of the wrong function.
    private var actions: [Int: JSValue] = [:]
    private var actionsBySurface: [String: [Int]] = [:]
    private var nextAction: Int
    private var nextWatch = 0
    /// The posts already seen, delivered or not: a post is looked at once.
    private var postsSeen: Set<String> = []
    private var latestPost: ModPost?

    /// `firstAction` is the first id its drawn elements get: above every id of the mod's earlier runs, so a click on
    /// what one of those drew is never taken for a click on something else.
    init(id: ModID, manifest: ModManifest, folder: URL, snapshot: ModCodeSnapshot, machine: ModMachine, transformer: ModTransformer,
         store: ModStore, postFolder: URL, connectors: ModConnectors, commands: [String: ModPinnedProgram] = [:], execPath: String? = nil,
         firstAction: Int = 0, links: Links) {
        self.id = id
        self.manifest = manifest
        self.folder = folder.resolvingSymlinksInPath()
        self.snapshot = snapshot
        self.machine = machine
        self.transformer = transformer
        self.store = store
        self.postFolder = postFolder
        self.connectors = connectors
        self.commands = commands
        self.execPath = execPath
        self.nextAction = firstAction
        self.links = links
    }

    var name: String { id.name }

    var commandInfos: [ModCommandInfo] { registrations.commands.map(\.info) }

    // MARK: - One call

    /// Starts a call: what it does counts for as long as `token` does.
    func begin(_ token: ModCallToken) {
        self.token = token
        result = ModCallResult()
        (toasts, sounds) = (0, 0)
        sessionsSeen = nil
    }

    /// What the call came to, once it has ended. `took` is the time it waited for the main actor.
    func takeResult() -> ModCallResult {
        defer { result = ModCallResult() }
        if registrationsChanged {
            registrationsChanged = false
            result.registered = ModRegistered(
                events: Set(registrations.listeners.map(\.event)), commands: commandInfos, themes: registrations.themes,
                labels: registrations.labels, hasSurfaces: !registrations.surfaces.isEmpty,
                canvasPage: registrations.canvasPage)
        }
        return result
    }

    /// Makes `call`. A mod with nothing registered for it is not entered.
    func make(_ call: ModCall) throws {
        switch call {
        case .register: try start()
        case .render: result.surfaces = try renderSurfaces()
        case .event(let event): try dispatch(event)
        case .command(let id): try runCommand(id)
        case .click(let action): result.clickMissed = try !perform(action)
        case .watch(let token): try runWatch(token)
        case .findPosts: result.posts = newPosts()
        case .post(let post): try dispatch(post: post)
        case .settle(let token, let outcome): try settle(token, outcome)
        case .unregister: try unregister()
        }
    }

    /// Fails a `$` call of a mod that was turned off, reloaded or failed while it runs.
    func requireRunning() throws {
        guard !token.isRevoked else { throw ModAPIError(message: "the mod was stopped") }
    }

    /// Asks the main actor, and waits for its answer: for the `$` calls that need it before the mod's JavaScript goes
    /// on. The wait is not counted as the mod's time.
    private func onMain<Answer: Sendable>(_ body: @escaping @MainActor @Sendable () throws -> Answer) throws -> Answer {
        let clock = ContinuousClock()
        let asked = clock.now
        defer { result.took += asked.duration(to: clock.now) }
        let token = token
        return try links.gate.ask {
            // Turned off while the question waited.
            guard !token.isRevoked else { throw ModAPIError(message: "the mod was stopped") }
            return try body()
        }
    }

    /// Drops the context and everything registered: nothing of the mod can run any more.
    func dispose() {
        // A request still in flight is cancelled and a program still running is killed: nothing of the mod
        // goes on after it.
        for call in pending.values { call.task?.cancel() }
        pending = [:]
        postsSeen = []
        latestPost = nil
        registrations = ModRegistrations()
        modules = [:]
        registerFunction = nil
        unregisterFunction = nil
        parse = nil
        stringify = nil
        typeOf = nil
        flatten = nil
        assign = nil
        actions = [:]
        actionsBySurface = [:]
        context = nil
    }

    // MARK: - The mod's own entries

    /// The pieces of `$`.
    private static let capabilities: [any ModCapability] = [
        ToastCapability(), StoreCapability(), WebDataCapability(), EventsCapability(), CommandCapability(), SurfacesCapability(),
        UICapability(), FSCapability(), DataCapability(), SessionCapability(), ThemeCapability(), SoundCapability(),
        OpenCapability(), HTTPCapability(), ExecCapability(),
    ]

    /// Loads `index.ts` and its imports, then calls `register($)`.
    private func start() throws {
        let context = machine.makeContext()
        self.context = context
        parse = context.evaluateScript("JSON.parse")
        stringify = context.evaluateScript("JSON.stringify")
        typeOf = context.evaluateScript("(function (value) { return typeof value })")
        flatten = context.evaluateScript(Self.flattenSource)
        assign = context.evaluateScript("""
        (function () {
          var keys = Object.keys;
          return function (type, fields) {
            var out = {}, names = keys(fields);
            for (var i = 0; i < names.length; i++) out[names[i]] = fields[names[i]];
            out.type = type;
            return out;
          };
        })()
        """)
        installConsole(in: context)
        try trackRejections(in: context)
        if hasData { try beginPosts() }
        try enter {
            guard let exports = loadModule(Self.entryFile) else { return }
            guard let register = exports.forProperty("register"), isFunction(register) else {
                throw ModFailure(message: "\(Self.entryFile) must export a function named register", file: Self.entryFile)
            }
            registerFunction = register
            if let unregister = exports.forProperty("unregister"), !unregister.isUndefined {
                guard isFunction(unregister) else {
                    throw ModFailure(message: "unregister must be a function", file: Self.entryFile)
                }
                unregisterFunction = unregister
            }
            let api = ModAPI(runtime: self, root: JSValue(newObjectIn: context))
            for capability in Self.capabilities { capability.install(into: api) }
            _ = register.call(withArguments: [api.root])
        }
    }

    /// Calls the mod's `unregister`, when it has one.
    private func unregister() throws {
        guard let unregisterFunction else { return }
        try enter { _ = unregisterFunction.call(withArguments: []) }
    }

    /// Calls every handler the mod registered for `event`, each with its own copy of the payload.
    private func dispatch(_ event: ModEvent) throws {
        for listener in registrations.listeners where listener.event == event.name {
            try enter {
                guard let payload = toJS(event.payload) else { return }
                _ = listener.handler.call(withArguments: [payload])
            }
        }
    }

    /// Runs the command with this id.
    private func runCommand(_ commandID: String) throws {
        guard let command = registrations.commands.first(where: { $0.info.id == commandID }) else { return }
        try whileUserAsks { try enter { _ = command.run.call(withArguments: []) } }
    }

    // MARK: - Files

    static let readLimit = 2 * 1024 * 1024
    /// The biggest image file a mod may show.
    static let imageLimit = 8 * 1024 * 1024
    /// The biggest video file a mod may show. AVFoundation reads it from the file, so it is never in memory.
    static let videoLimit = 256 * 1024 * 1024
    /// The biggest audio file a mod may play, read by AVFoundation from the file too.
    static let audioLimit = 256 * 1024 * 1024
    static let listLimit = 5000
    static let watchLimit = 8

    /// Where `$.fs` may go: the project for a repo mod, the mod folder for a user mod.
    private var fsScope: (root: URL, outside: String) {
        switch id.scope {
        case .user: return (folder, "the mod folder: a user mod sees only its own folder")
        case .repo(let project): return (URL(fileURLWithPath: project), "this repo: a repo mod sees only its own project")
        }
    }

    private func fsPath(_ path: String, call: String) throws -> (url: URL, isFolder: Bool?) {
        guard !path.isEmpty else { throw ModAPIError(message: "\(call) needs a path") }
        let scope = fsScope
        guard let url = ModFiles.resolve(path, in: scope.root) else {
            throw ModAPIError(message: #"\#(call): "\#(path)" is outside \#(scope.outside)"#)
        }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return (url, nil) }
        return (url, isFolder.boolValue)
    }

    func readFile(_ path: String) throws -> String {
        let (url, isFolder) = try fsPath(path, call: "$.fs.read")
        guard let isFolder else { throw ModAPIError(message: #"$.fs.read: no such file "\#(path)""#) }
        guard !isFolder else { throw ModAPIError(message: #"$.fs.read: "\#(path)" is a folder, not a file"#) }
        let data: Data
        do {
            data = try ModFiles.readRegularFile(url, in: fsScope.root, limit: Self.readLimit)
        } catch let error as ModFiles.ReadError {
            switch error {
            case .missing: throw ModAPIError(message: #"$.fs.read: no such file "\#(path)""#)
            case .outside: throw ModAPIError(message: #"$.fs.read: "\#(path)" is outside \#(fsScope.outside)"#)
            case .notRegular: throw ModAPIError(message: #"$.fs.read: "\#(path)" is not a regular file"#)
            case .tooLarge(let size):
                throw ModAPIError(message: #"$.fs.read: "\#(path)" is \#((size + 1023) / 1024) KB, over the \#(Self.readLimit / 1024) KB limit"#)
            case .unreadable(let why): throw ModAPIError(message: #"$.fs.read: "\#(path)" could not be read: \#(why)"#)
            }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw ModAPIError(message: #"$.fs.read: "\#(path)" is not UTF-8 text"#)
        }
        return text
    }

    func registerWebMedia(_ path: String) throws -> String {
        guard !path.split(separator: "/").contains("..") else {
            throw ModAPIError(message: "$.web.media: paths outside this mod's scope are not allowed")
        }
        let url: URL
        let root: URL
        if path.hasPrefix("/") {
            guard hasData, let post = ModFiles.contained(URL(fileURLWithPath: path), in: postFolder) else {
                throw ModAPIError(message: "$.web.media: path is outside this mod's scope")
            }
            url = post; root = postFolder
        } else {
            let (file, isFolder) = try fsPath(path, call: "$.web.media")
            guard isFolder == false else { throw ModAPIError(message: "$.web.media: missing file or not a regular file: \(path)") }
            url = file; root = fsScope.root
        }
        let header: Data
        do {
            header = try ModFiles.inspectRegularFile(url, in: root, limit: Self.videoLimit, header: 16).header
        } catch {
            throw ModAPIError(message: "$.web.media: cannot read media \(path): \(error)")
        }
        let mime: String
        if let kind = ModAudioFormat.fileExtension(forHeader: header) {
            mime = ["mp3": "audio/mpeg", "wav": "audio/wav", "m4a": "audio/mp4", "aac": "audio/aac", "flac": "audio/flac"][kind]!
        } else if let kind = ModVideoFormat.fileExtension(forHeader: header) {
            mime = kind == "mov" ? "video/quicktime" : "video/mp4"
        } else if header.starts(with: [0xff, 0xd8, 0xff]) { mime = "image/jpeg" }
        else if header.starts(with: [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]) { mime = "image/png" }
        else { throw ModAPIError(message: "$.web.media: \(path) is not a supported image, audio or video") }
        if let found = webMedia.first(where: { $0.value.path == url.path }) { return "media/\(found.key)" }
        guard webMedia.count < 2000 else { throw ModAPIError(message: "$.web.media: at most 2000 media files per mod") }
        let token = UUID().uuidString.lowercased()
        webMedia[token] = ModWebMedia(path: url.path, root: root.path, mime: mime)
        result.webMedia = webMedia
        return "media/\(token)"
    }

    /// The entries of a folder, by name: `{ name, isDirectory, size }`.
    func listFolder(_ path: String) throws -> JSValue {
        let (url, isFolder) = try fsPath(path, call: "$.fs.list")
        guard let isFolder else { throw ModAPIError(message: #"$.fs.list: no such folder "\#(path)""#) }
        guard isFolder else { throw ModAPIError(message: #"$.fs.list: "\#(path)" is a file, not a folder"#) }
        guard let context else { throw ModAPIError(message: "the mod is not running") }
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        let listing: (urls: [URL], over: Bool)
        do { listing = try ModFiles.entries(of: url, limit: Self.listLimit) } catch {
            throw ModAPIError(message: #"$.fs.list: "\#(path)" could not be read: \#(error)"#)
        }
        guard !listing.over else {
            throw ModAPIError(message: #"$.fs.list: "\#(path)" has more than \#(Self.listLimit) entries"#)
        }
        let entries = listing.urls
        let list = JSValue(newArrayIn: context)!
        for (index, entry) in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).enumerated() {
            let values = try? entry.resourceValues(forKeys: Set(keys))
            let object = JSValue(newObjectIn: context)!
            object.setValue(entry.lastPathComponent, forProperty: "name")
            object.setValue(values?.isDirectory ?? false, forProperty: "isDirectory")
            object.setValue(values?.fileSize ?? 0, forProperty: "size")
            list.setValue(object, at: index)
        }
        return list
    }

    func watchFolder(_ path: String, handler: JSValue) throws {
        let (url, isFolder) = try fsPath(path, call: "$.fs.watch")
        guard let isFolder else { throw ModAPIError(message: #"$.fs.watch: no such folder "\#(path)""#) }
        guard isFolder else { throw ModAPIError(message: #"$.fs.watch: "\#(path)" is a file: it watches folders"#) }
        guard registrations.watches.count < Self.watchLimit else {
            throw ModAPIError(message: "a mod may watch at most \(Self.watchLimit) folders")
        }
        let token = nextWatch
        nextWatch += 1
        let watch = links.watch
        try onMain { try watch(url, token) }
        registrations.watches.append(.init(token: token, handler: handler))
    }

    /// A folder the mod watches changed.
    private func runWatch(_ token: Int) throws {
        guard let watch = registrations.watches.first(where: { $0.token == token }) else { return }
        try enter { _ = watch.handler.call(withArguments: []) }
    }

    // MARK: - Posts

    var hasData: Bool { manifest.permissions.contains(.data) }

    /// Makes the post folder, starts watching it, and notes what is in it: those posts are not delivered, and
    /// the newest one is what `$.data.latest()` says. A post that cannot be read is reported and skipped.
    private func beginPosts() throws {
        do { try FileManager.default.createDirectory(at: postFolder, withIntermediateDirectories: true) } catch {
            throw ModFailure(message: "the post folder \(postFolder.path) could not be made: \(error.localizedDescription)")
        }
        // Watching first: a post that comes while the folder is looked at is then seen by the watch.
        do {
            let (watchPosts, folder) = (links.watchPosts, postFolder)
            try onMain { try watchPosts(folder) }
        } catch {
            throw ModFailure(message: "posts cannot be watched: \((error as? ModFailure)?.message ?? error.localizedDescription)")
        }
        let names: [String]
        do { names = try ModPosts.names(in: postFolder) } catch {
            throw ModFailure(message: (error as? ModPostError)?.errorDescription ?? "\(error)")
        }
        postsSeen = Set(names)
        for name in names.reversed() {
            do {
                latestPost = try ModPosts.read(name, in: postFolder)
                break
            } catch {
                result.said.append(.postProblem(ModFailure(message: (error as? ModPostError)?.errorDescription ?? "\(error)")))
            }
        }
    }

    /// The posts that came since the last look, oldest first. One that cannot be read is reported, once, and
    /// skipped.
    private func newPosts() -> [ModPost] {
        let names: [String]
        do { names = try ModPosts.names(in: postFolder) } catch {
            result.said.append(.postProblem(ModFailure(message: (error as? ModPostError)?.errorDescription ?? "\(error)")))
            return []
        }
        var fresh: [ModPost] = []
        for name in names where !postsSeen.contains(name) {
            postsSeen.insert(name)
            do { fresh.append(try ModPosts.read(name, in: postFolder)) } catch {
                result.said.append(.postProblem(ModFailure(message: (error as? ModPostError)?.errorDescription ?? "\(error)")))
            }
        }
        // A post pruned away is forgotten, so the set stays as small as the folder.
        postsSeen.formIntersection(names)
        return fresh
    }

    /// Hands `post` to every `$.data.on` handler, each with its own copy.
    private func dispatch(post: ModPost) throws {
        latestPost = post
        for handler in registrations.dataHandlers {
            try enter {
                guard let payload = toJS(post.json) else { return }
                _ = handler.call(withArguments: [payload])
            }
        }
    }

    /// `$.data.latest()`: the newest post, or `null`.
    func latestPostValue() throws -> JSValue? {
        guard let context else { throw ModAPIError(message: "the mod is not running") }
        return latestPost.flatMap { toJS($0.json) } ?? JSValue(nullIn: context)
    }

    func add(dataHandler: JSValue) { registrations.dataHandlers.append(dataHandler) }

    // MARK: - Sessions

    func sessionList() throws -> JSValue? {
        toJS(.array(try sessions().map(\.json)))
    }

    /// The sessions the mod may see. Asked for once in a call, so that the call sees one state of them however often
    /// it looks, as it would if linkC stood still for it.
    private func sessions() throws -> [ModSessionSnapshot] {
        if let sessionsSeen { return sessionsSeen }
        let seen = try onMain(links.sessions)
        sessionsSeen = seen
        return seen
    }

    func send(_ text: String, toSession id: String) throws {
        let send = links.sendToSession
        try onMain { try send(id, text) }
    }

    /// Puts `badge` on the session with this id, in place of the mod's earlier label there. `call` names the
    /// call in the error for a session the mod cannot see.
    func label(session id: String, with badge: ModBadge?, call: String) throws {
        guard try sessions().contains(where: { $0.id == id }) else {
            let place = self.id.scope.project == nil ? "" : " in this project"
            throw ModAPIError(message: #"\#(call): no session "\#(ModText.line(id, limit: 80))"\#(place)"#)
        }
        if let badge {
            if let index = registrations.labels.firstIndex(where: { $0.session == id }) {
                registrations.labels[index].badge = badge
            } else {
                registrations.labels.append((id, badge))
            }
        } else {
            registrations.labels.removeAll { $0.session == id }
        }
        registrationsChanged = true
    }

    // MARK: - Connectors

    private enum Connector { case fetch, exec }

    /// A `$.http.fetch` or `$.exec` whose promise is not settled yet.
    private struct Pending {
        let kind: Connector
        let resolve: JSValue
        let reject: JSValue
        var task: Task<Void, Never>?
    }

    private var pending: [Int: Pending] = [:]
    private var nextPending = 0

    /// `$.open(target)`: an http(s) link, a file or folder `$.fs` reaches whose opening cannot run code, or
    /// `app:<bundle id>`, while a click or a command runs. Anything else throws, and nothing is opened.
    func open(_ target: String) throws {
        let call = "$.open"
        guard gesture else {
            throw ModAPIError(message: "\(call) works only while a click or a command runs: it opens what the user asked for")
        }
        if target.hasPrefix("app:") {
            let bundleID = String(target.dropFirst(4))
            guard ModOpenRules.isValidBundleID(bundleID) else {
                throw ModAPIError(message: #"\#(call): "\#(target)" is not app:<bundle id>, such as app:com.apple.iCal"#)
            }
            try reach(.app(bundleID: bundleID), call: call)
            return
        }
        if let scheme = ModOpenRules.scheme(of: target) {
            guard scheme == "https" || scheme == "http", let url = URL(string: target), let host = url.host, !host.isEmpty else {
                throw ModAPIError(message: #"\#(call): "\#(target)" is not an http(s) link, a file this mod can read, or app:<bundle id>"#)
            }
            try reach(.web(url), call: call)
            return
        }
        let (url, isFolder) = try fsPath(target, call: call)
        guard let isFolder else { throw ModAPIError(message: #"\#(call): no such file "\#(target)""#) }
        let workspace = connectors.workspace
        guard try !onMain({ ModOpenRules.couldRun(url, isFolder: isFolder, isPackage: workspace.isPackage) }) else {
            throw ModAPIError(message: #"\#(call): "\#(target)" could run code when opened, so it is not opened"#)
        }
        guard isFolder || ModOpenRules.isOpenableContent(url) else {
            throw ModAPIError(message: #"\#(call): "\#(target)" is not a kind of file linkC opens: text, pictures, sound, video or documents"#)
        }
        try reach(.file(url), call: call)
    }

    private func reach(_ target: ModOpenTarget, call: String) throws {
        let (workspace, roots) = (connectors.workspace, connectors.appRoots)
        do { try onMain { try ModOpener.open(target, workspace: workspace, roots: roots) } } catch let error as ModAPIError {
            throw error
        } catch {
            throw ModAPIError(message: "\(call): \((error as? ModFailure)?.message ?? error.localizedDescription)")
        }
    }

    /// Header names linkC or the network sets, never a mod.
    static let reservedHeaders: Set<String> = [
        "host", "content-length", "connection", "transfer-encoding", "upgrade", "keep-alive", "te", "trailer", "expect",
        "proxy-authorization", "proxy-connection",
    ]
    static let fetchMethods: Set<String> = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"]
    static let headerLimit = 64

    /// `$.http.fetch(url, { method, headers, body })`: a Promise of `{ status, headers, text }`. The URL must be
    /// https on port 443 and its host one `mod.json` lists exactly; so must every redirect.
    func fetch(_ raw: String, method: String, headers: [String: String], body: String?) throws -> JSValue {
        let call = "$.http.fetch"
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else {
            throw ModAPIError(message: #"\#(call): "\#(raw)" is not a URL"#)
        }
        guard scheme == "https" else { throw ModAPIError(message: #"\#(call): only https is fetched, not "\#(raw)""#) }
        guard url.port == nil || url.port == 443 else {
            throw ModAPIError(message: #"\#(call): only port 443 is fetched, not "\#(raw)""#)
        }
        let host = url.host?.lowercased() ?? ""
        let hosts = Set(manifest.netHosts)
        guard hosts.contains(host) else {
            throw ModAPIError(message: #"\#(call): "\#(host)" is not in mod.json's "net" list"#)
        }
        guard Self.fetchMethods.contains(method) else {
            throw ModAPIError(message: #"\#(call): method "\#(method)" is not one of \#(Self.fetchMethods.sorted().joined(separator: ", "))"#)
        }
        guard headers.count <= Self.headerLimit else { throw ModAPIError(message: "\(call): at most \(Self.headerLimit) headers") }
        for (name, value) in headers {
            guard name.range(of: #"^[!#$%&'*+.^_`|~0-9A-Za-z-]+\z"#, options: .regularExpression) != nil else {
                throw ModAPIError(message: #"\#(call): "\#(name)" is not a header name"#)
            }
            guard !Self.reservedHeaders.contains(name.lowercased()) else {
                throw ModAPIError(message: #"\#(call): the "\#(name)" header is set by linkC, not by a mod"#)
            }
            // By scalar: "\r\n" is one Character, equal to neither "\r" nor "\n".
            guard !value.unicodeScalars.contains(where: { $0 == "\r" || $0 == "\n" || $0 == "\0" }) else {
                throw ModAPIError(message: #"\#(call): the "\#(name)" header has a line break in its value"#)
            }
        }
        let data = body.map { Data($0.utf8) }
        if let data {
            guard method != "GET", method != "HEAD" else { throw ModAPIError(message: "\(call): a \(method) request has no body") }
            guard data.count <= connectors.limits.fetchBodyLimit else {
                throw ModAPIError(message: "\(call): the body is over the \(connectors.limits.fetchBodyLimit / 1_048_576) MB limit")
            }
        }
        let request = ModHTTPRequest(url: url, method: method, headers: headers, body: data)
        let transport = connectors.http
        let limits = connectors.limits
        return try promise(.fetch, call: call, limit: limits.fetchesInFlight, noun: "requests") {
            let allow: @Sendable (URL) -> Bool = { target in
                target.scheme?.lowercased() == "https" && (target.port == nil || target.port == 443)
                    && hosts.contains(target.host?.lowercased() ?? "")
            }
            let response = try await transport.send(request, limits: limits, allowRedirect: allow)
            guard let text = String(data: response.body, encoding: .utf8) else {
                throw ModFailure(message: "the response from \(host) is not UTF-8 text")
            }
            return .object([
                "status": .int(response.status), "headers": .object(response.headers.mapValues { .string($0) }), "text": .string(text),
            ])
        }
    }

    static let argumentLimit = 256 * 1024

    /// `$.exec(command, args)`: a Promise of `{ code, stdout, stderr }`. `command` is one `mod.json` lists, and
    /// runs from the path pinned for it, with `args` as its argument array: arguments one of its entries allows.
    func exec(_ command: String, arguments: [String]) throws -> JSValue {
        let call = "$.exec"
        guard let program = commands[command] else {
            throw ModAPIError(message: #"\#(call): "\#(command)" is not in mod.json's "exec" list"#)
        }
        guard manifest.allowsExec(command, arguments: arguments) else {
            throw ModAPIError(message: #"\#(call): mod.json's "exec" list does not allow "\#(command)" with these arguments"#)
        }
        guard arguments.allSatisfy({ !$0.utf8.contains(0) }) else { throw ModAPIError(message: "\(call): an argument holds a NUL character") }
        guard arguments.reduce(0, { $0 + $1.utf8.count + 1 }) <= Self.argumentLimit else {
            throw ModAPIError(message: "\(call): the arguments are over \(Self.argumentLimit / 1024) KB")
        }
        let folder: URL
        switch id.scope {
        case .user: folder = FileManager.default.homeDirectoryForCurrentUser
        case .repo(let project): folder = URL(fileURLWithPath: project)
        }
        let launcher = connectors.exec
        let limits = connectors.limits
        let path = execPath
        let executable = program.path
        let name = (executable as NSString).lastPathComponent
        return try promise(.exec, call: call, limit: limits.execsAtOnce, noun: "programs") {
            // The program trusted is the one pinned as the mod loaded: other bytes at its path do not run.
            let now: String
            do { now = try ModCommandResolver.digest(of: executable) } catch {
                throw ModFailure(message: "\(executable) could not be read: \(error.localizedDescription)")
            }
            guard now == program.digest else {
                throw ModFailure(
                    message: "\(executable) changed since the mod loaded, so it was not run: turn the mod off and on to use the new one")
            }
            let result = try await launcher.run(executable, arguments: arguments, in: folder, path: path, limits: limits)
            guard let stdout = String(data: result.stdout, encoding: .utf8) else {
                throw ModFailure(message: "what \(name) wrote to stdout is not UTF-8 text")
            }
            guard let stderr = String(data: result.stderr, encoding: .utf8) else {
                throw ModFailure(message: "what \(name) wrote to stderr is not UTF-8 text")
            }
            return .object(["code": .int(Int(result.code)), "stdout": .string(stdout), "stderr": .string(stderr)])
        }
    }

    /// A Promise in the mod's context for `work`, which runs on neither the main thread nor the mod's. Its outcome waits
    /// its turn among the calls into the mod, and `settle` enters the mod with it like any other call.
    private func promise(
        _ kind: Connector, call: String, limit: Int, noun: String, work: @escaping @Sendable () async throws -> JSONValue
    ) throws -> JSValue {
        guard let context else { throw ModAPIError(message: "the mod is not running") }
        let running = pending.values.filter { $0.kind == kind }.count
        guard running < limit else {
            throw ModAPIError(message: "\(call): a mod may have at most \(limit) \(noun) at once")
        }
        var settle: (resolve: JSValue, reject: JSValue)?
        let promise = JSValue(newPromiseIn: context) { resolve, reject in
            if let resolve, let reject { settle = (resolve, reject) }
        }
        guard let promise, let settle else { throw ModAPIError(message: "\(call) could not make a promise") }
        let token = nextPending
        nextPending += 1
        pending[token] = Pending(kind: kind, resolve: settle.resolve, reject: settle.reject)
        let ended = links.ended
        pending[token]?.task = Task.detached {
            let outcome: Result<JSONValue, ModFailure>
            do {
                outcome = .success(try await work())
            } catch {
                let said = (error as? ModFailure)?.message ?? (error is CancellationError ? "cancelled: the mod stopped" : "\(error)")
                outcome = .failure(ModFailure(message: "\(call): \(said)"))
            }
            ended(token, outcome)
        }
        return promise
    }

    /// Resolves or rejects the promise of `token` in the mod: its callbacks run now, under the time limit, and
    /// one that throws, or a rejection nothing catches, fails the call.
    private func settle(_ token: Int, _ outcome: Result<JSONValue, ModFailure>) throws {
        guard let call = pending.removeValue(forKey: token) else { return }
        try enter {
            guard let context else { return }
            switch outcome {
            case .success(let json):
                guard let value = toJS(json) else { throw ModFailure(message: "linkC could not hand the result to the mod") }
                _ = call.resolve.call(withArguments: [value])
            case .failure(let failure):
                guard let error = JSValue(newErrorFromMessage: failure.message, in: context) else {
                    throw ModFailure(message: "linkC could not hand the error to the mod: \(failure.message)")
                }
                _ = call.reject.call(withArguments: [error])
            }
        }
    }

    // MARK: - Drawing

    /// Turns a render's result into plain data: each function in it is set aside (the tree holds `{"$fn": n}`
    /// in its place) and the tree is read as JSON. Written to keep `Array.isArray` and `Object.keys` as they
    /// were when the mod started, and to stop at a tree nested deeper than any element may be.
    private static let flattenSource = """
    (function () {
      var isArray = Array.isArray, keys = Object.keys, limit = 40, maxValues = 20000, maxString = 100000, maxText = 1000000;
      return function (value) {
        var fns = [], values = 0, text = 0;
        function tooLarge(what) { throw new Error('the tree is too large: ' + what); }
        function walk(v, depth) {
          if (++values > maxValues) tooLarge('more than ' + maxValues + ' values');
          if (typeof v === 'function') { fns.push(v); return { '$fn': fns.length - 1 }; }
          if (typeof v === 'string') {
            if (v.length > maxString) tooLarge('a string of more than ' + maxString + ' characters');
            text += v.length;
            if (text > maxText) tooLarge('more than ' + maxText + ' characters of text');
            return v;
          }
          if (v === null || typeof v !== 'object') return v;
          if (depth > limit) throw new Error('the tree is nested too deeply');
          var out;
          if (isArray(v)) {
            if (v.length > maxValues) tooLarge('more than ' + maxValues + ' values');
            out = []; for (var i = 0; i < v.length; i++) out.push(walk(v[i], depth + 1)); return out;
          }
          out = {}; var names = keys(v);
          if (names.length > maxValues) tooLarge('more than ' + maxValues + ' values');
          for (var j = 0; j < names.length; j++) out[names[j]] = walk(v[names[j]], depth + 1);
          return out;
        }
        return { tree: walk(value, 0), fns: fns };
      };
    })()
    """

    /// What a render returned, as JSON, and the functions in it.
    private func flattened(_ value: JSValue) throws -> (json: JSONValue?, functions: [JSValue]) {
        guard let flatten, let context, let result = flatten.call(withArguments: [value]) else {
            throw ModFailure(message: "the mod is not running")
        }
        if let exception = context.exception {
            context.exception = nil
            throw ModFailure(message: ModText.line(exception.forProperty("message")?.toString() ?? "unreadable", limit: Self.messageLimit))
        }
        let tree = result.forProperty("tree") ?? JSValue(undefinedIn: context)!
        guard !tree.isUndefined else { return (nil, []) }
        let fns = result.forProperty("fns")
        let count = Int(fns?.forProperty("length")?.toInt32() ?? 0)
        return (try json(from: tree, call: "a render"), (0..<count).compactMap { fns?.atIndex($0) })
    }

    /// A copy of `fields` with the element's `type`: what `$.ui.<type>` returns.
    func makeElement(_ type: String, from fields: JSValue) -> JSValue? {
        assign?.call(withArguments: [type, fields])
    }

    /// Whether `value` is a good element: what the `$.ui.*` builders check, so a mistake is reported at
    /// the line that made it.
    func validate(element value: JSValue) throws {
        let (json, functions) = try flattened(value)
        guard let json else { throw ModAPIError(message: "an element is an object made with $.ui.*") }
        do {
            _ = try ModElement.decodeOne(json, functionCount: functions.count)
        } catch let error as ModElementError {
            throw ModAPIError(message: error.description)
        }
    }

    /// Runs every render the mod registered and returns what they drew. Each is its own entry into the mod's
    /// JavaScript, with its own time limit. A render that throws, runs long or returns something that is not
    /// a tree of elements is a `ModFailure`, and the mod draws nothing.
    private func renderSurfaces() throws -> [ModSurface] {
        var drawn: [ModSurface] = []
        // One budget for the whole pass: each render has its own time limit, and without this a mod with many
        // surfaces could hold its own clicks up for the sum of them. It counts the time this thread ran, as
        // JavaScriptCore's limit does: a busy Mac, or a wait for the main actor, is not the mod's doing.
        let started = Self.threadTime()
        for surface in registrations.surfaces {
            let key = "\(surface.kind.rawValue)#\(surface.id)"
            var elements: [ModElement] = []
            try enter {
                rendering = true
                defer { rendering = false }
                guard let value = surface.render.call(withArguments: []), context?.exception == nil else { return }
                let what = #"\#(surface.kind.rawValue) "\#(surface.id)""#
                let flat: (json: JSONValue?, functions: [JSValue])
                do { flat = try flattened(value) } catch let failure as ModFailure {
                    throw ModFailure(message: "\(what): \(failure.message)")
                }
                let (json, functions) = flat
                guard let json else {
                    throw ModFailure(message: "\(what): a render returned nothing: it must return an array of elements")
                }
                do {
                    elements = try ModElement.decodeRender(
                        json, functionCount: functions.count, firstAction: nextAction, inline: surface.kind == .bar)
                } catch let error as ModElementError {
                    throw ModFailure(message: "\(what): \(error.description)")
                }
                elements = try elements.map { try resolvingFiles($0, in: what) }
                for id in actionsBySurface[key] ?? [] { actions[id] = nil }
                actionsBySurface[key] = functions.indices.map { nextAction + $0 }
                for (index, function) in functions.enumerated() { actions[nextAction + index] = function }
                nextAction += functions.count
            }
            drawn.append(ModSurface(mod: id, kind: surface.kind, surfaceID: surface.id, title: surface.title, elements: elements))
            let took = Self.threadTime() - started
            if took > .seconds(machine.timeLimit) {
                throw ModFailure(message: "its renders took \(Int((took / .milliseconds(1)).rounded())) ms together, "
                    + "over the \(Int((machine.timeLimit * 1000).rounded())) ms for one pass")
            }
        }
        return drawn
    }

    /// How long this thread has run.
    private static func threadTime() -> Duration { .nanoseconds(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) }

    /// `element` with each image's and video's path made the file it names. A file outside what `$.fs` may reach
    /// fails the render: a mod does not get to show files it cannot read.
    private func resolvingFiles(_ element: ModElement, in what: String) throws -> ModElement {
        switch element {
        case .image(let path, let maxHeight, _):
            let (url, root, outside) = try locate(path, kind: "Image", in: what)
            let name = (path as NSString).lastPathComponent
            let source: ModImageSource
            do {
                source = .bytes(try ModFiles.readRegularFile(url, in: root, limit: Self.imageLimit))
            } catch ModFiles.ReadError.outside {
                throw outside
            } catch ModFiles.ReadError.missing {
                source = .problem("no image at \(name)")
            } catch ModFiles.ReadError.notRegular {
                source = .problem("\(name) is not a regular file")
            } catch ModFiles.ReadError.tooLarge(let size) {
                source = .problem("\(name) is \((size + 1_048_575) / 1_048_576) MB, over the \(Self.imageLimit / 1_048_576) MB limit")
            } catch ModFiles.ReadError.unreadable(let why) {
                source = .problem("\(name) could not be read: \(why)")
            }
            return .image(path: url.path, maxHeight: maxHeight, source: source)
        case .video(let path, let maxHeight, _):
            let source = try media(path, kind: "Video", noun: "video", limit: Self.videoLimit, in: what) { header in
                ModVideoFormat.fileExtension(forHeader: header) == nil ? "is not an MP4, MOV or M4V video" : nil
            }
            return .video(path: source.path, maxHeight: maxHeight, source: source.source)
        case .audio(let path, let title, _):
            let source = try media(path, kind: "Audio", noun: "audio", limit: Self.audioLimit, in: what) { header in
                ModAudioFormat.fileExtension(forHeader: header) == nil ? "is not an MP3, WAV, M4A, AAC or FLAC file" : nil
            }
            return .audio(path: source.path, title: title, source: source.source)
        case .row(let children): return .row(try children.map { try resolvingFiles($0, in: what) })
        case .column(let children): return .column(try children.map { try resolvingFiles($0, in: what) })
        default: return element
        }
    }

    /// The video or audio file `path` names, checked by its first `headerLength` bytes (`refuse` says what is
    /// wrong with them, or nil) and its size. Only the first bytes are read: AVFoundation plays it from the file.
    private func media(
        _ path: String, kind: String, noun: String, limit: Int, in what: String, refuse: (Data) -> String?
    ) throws -> (path: String, source: ModMediaSource) {
        let (url, root, outside) = try locate(path, kind: kind, in: what)
        let name = (path as NSString).lastPathComponent
        do {
            let (info, header) = try ModFiles.inspectRegularFile(url, in: root, limit: limit, header: ModVideoFormat.headerLength)
            if let why = refuse(header) { return (url.path, .problem("\(name) \(why)")) }
            return (url.path, .file(ModMediaFile(path: url.path, info: info)))
        } catch ModFiles.ReadError.outside {
            throw outside
        } catch ModFiles.ReadError.missing {
            return (url.path, .problem("no \(noun) at \(name)"))
        } catch ModFiles.ReadError.notRegular {
            return (url.path, .problem("\(name) is not a regular file"))
        } catch ModFiles.ReadError.tooLarge(let size) {
            return (url.path, .problem("\(name) is \((size + 1_048_575) / 1_048_576) MB, over the \(limit / 1_048_576) MB limit"))
        } catch ModFiles.ReadError.unreadable(let why) {
            return (url.path, .problem("\(name) could not be read: \(why)"))
        }
    }

    /// The file an element's `path` names and the root it lies in: what `$.fs` may reach, and for a mod with
    /// `data` also its own post folder, where the files posted to it are copied. Nothing else: a path outside
    /// both is the failure returned with it, thrown here and by the read when a link leads out.
    private func locate(_ path: String, kind: String, in what: String) throws -> (url: URL, root: URL, outside: ModFailure) {
        let scope = fsScope
        let roots = [scope.root] + (hasData ? [postFolder] : [])
        let outside = ModFailure(
            message: #"\#(what): \#(kind) "\#(path)" is outside \#(scope.outside)\#(hasData ? " (or its own posts)" : "")"#)
        guard let (url, root) = roots.lazy.compactMap({ root in ModFiles.resolve(path, in: root).map { ($0, root) } }).first else {
            throw outside
        }
        return (url, root, outside)
    }

    /// Runs what a click on an element asked for. False when the element has been drawn over since.
    private func perform(_ action: ModActionID) throws -> Bool {
        guard let function = actions[action.raw] else { return false }
        try whileUserAsks { try enter { _ = function.call(withArguments: []) } }
        return true
    }

    /// Runs `work`, a click or a command, as what the user asked for.
    private func whileUserAsks(_ work: () throws -> Void) rethrows {
        gesture = true
        defer { gesture = false }
        try work()
    }

    // MARK: - Entering JavaScript

    /// Runs `work` under the time limit. What JavaScript threw, a cut-off, or a `ModFailure` from the work
    /// comes out as a thrown `ModFailure` carrying the file and line.
    private func enter(_ work: () throws -> Void) throws {
        guard let context else { throw ModFailure(message: "the mod is not running") }
        try requireRunning()
        // The time limit and the context's exception belong to the run in progress: a second entry would
        // reset both under it. Refused, loudly, and the host turns the mod off.
        guard running == 0 else {
            throw ModFailure(message: "linkC called the mod again while it was still running a call (re-entry is refused)")
        }
        machine.beginRun()
        context.exception = nil
        uncaughtRejection = nil
        running += 1
        defer { running -= 1 }
        do {
            try work()
        } catch {
            _ = machine.endRun()
            context.exception = nil
            uncaughtRejection = nil
            throw error
        }
        let cutOff = machine.endRun()
        let rejection = uncaughtRejection
        uncaughtRejection = nil
        if let exception = context.exception {
            context.exception = nil
            throw failure(from: exception, cutOff: cutOff)
        }
        // The watchdog's word stands even when the mod caught what it saw: a call that ran over is over.
        if let cutOff {
            throw ModFailure(
                message: "ran longer than \(Int((machine.timeLimit * 1000).rounded())) ms and was stopped", file: cutOff.file, line: cutOff.line)
        }
        if let rejection { throw rejection }
    }

    /// Has JavaScriptCore say which promises were rejected with nothing to catch them. It says so once the
    /// callbacks waiting to run have run, which is before the call that rejected them returns: the call fails
    /// with it, the way it would with a throw.
    private func trackRejections(in context: JSContext) throws {
        let tracker: @convention(block) () -> Void = { [weak self] in
            guard let self else { return }
            let arguments = JSContext.currentArguments() as? [JSValue] ?? []
            guard let reason = arguments.dropFirst().first ?? arguments.first else { return }
            let thrown = self.failure(from: reason, cutOff: nil)
            let failure = ModFailure(message: "uncaught (in promise): \(thrown.message)", file: thrown.file, line: thrown.line)
            if self.running > 0 {
                if self.uncaughtRejection == nil { self.uncaughtRejection = failure }
            } else {
                self.links.failedLater(failure)
            }
        }
        guard let handler = JSValue(object: unsafeBitCast(tracker, to: AnyObject.self), in: context) else {
            throw ModFailure(message: "uncaught promise rejections cannot be watched in this mod's context")
        }
        try machine.trackRejections(in: context, handler: handler)
    }

    /// What a thrown value says went wrong, and where. An `Error` carries its file and line; so does an
    /// error this runtime raised for another file. A value that is not an `Error` (`throw "x"`) says
    /// nothing of where it came from, and no place is made up for it.
    private func failure(from exception: JSValue, cutOff: ModMachine.CutOff?) -> ModFailure {
        if let cutOff {
            return ModFailure(
                message: "ran longer than \(Int((machine.timeLimit * 1000).rounded())) ms and was stopped",
                file: cutOff.file, line: cutOff.line)
        }
        func text(_ property: String) -> String? {
            guard exception.isObject, let value = exception.forProperty(property), value.isString,
                  let string = value.toString(), !string.isEmpty else { return nil }
            return string
        }
        func number(_ property: String) -> Int? {
            guard exception.isObject, let value = exception.forProperty(property), value.isNumber else { return nil }
            return Int(value.toInt32())
        }
        let message = ModText.line(text("message") ?? exception.toString() ?? "unknown error", limit: Self.messageLimit)
        // `modFile` and `modLine` are set on errors this runtime raised for a file other than the one running.
        let file = (text("modFile") ?? text("sourceURL")).map { ModText.line($0.removingPercentEncoding ?? $0, limit: Self.fileLimit) }
        let line = text("modFile") != nil ? number("modLine") : number("line")
        return ModFailure(message: message, file: file, line: file == nil ? nil : line)
    }

    // MARK: - Modules

    /// Evaluates the module at `path` (relative to the mod folder) once, and returns its `exports`; nil when
    /// the module threw, leaving the exception in the context for the outermost `enter` to report. The source
    /// is the snapshot's: a module that is not in it is not found, whatever is on the disk.
    private func loadModule(_ path: String) -> JSValue? {
        if let cached = modules[path] { return cached.forProperty("exports") }
        guard let context else { return nil }
        guard let bytes = snapshot.files[path] else {
            raise(ModFailure(message: "\(path) not found", file: path), in: context)
            return nil
        }
        guard let source = String(data: bytes, encoding: .utf8) else {
            raise(ModFailure(message: "\(path) is unreadable: it is not valid UTF-8", file: path), in: context)
            return nil
        }
        let code: String
        do {
            code = try transformer.transform(source, file: path)
        } catch let failure as ModFailure {
            raise(failure, in: context)
            return nil
        } catch {
            raise(ModFailure(message: "\(path) could not be compiled: \(error.localizedDescription)", file: path), in: context)
            return nil
        }
        // On one line with the code's first, so no line moves.
        let wrapped = "(function (exports, require, module) {" + code + "\n})"
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let function = context.evaluateScript(wrapped, withSourceURL: URL(string: encoded))
        guard context.exception == nil, let function else { return nil }

        let module = JSValue(newObjectIn: context)!
        let exports = JSValue(newObjectIn: context)!
        module.setValue(exports, forProperty: "exports")
        modules[path] = module
        let directory = (path as NSString).deletingLastPathComponent
        _ = function.call(withArguments: [exports, makeRequire(from: directory, in: context), module])
        guard context.exception == nil else { return nil }
        return module.forProperty("exports")
    }

    /// `require` for a module in `directory`: relative files inside the mod folder, and nothing else.
    private func makeRequire(from directory: String, in context: JSContext) -> JSValue {
        let block: @convention(block) (JSValue) -> Any? = { [weak self] specifier in
            guard let self, let context = self.context else { return nil }
            do {
                let path = try self.resolve(specifier.isString ? specifier.toString() ?? "" : "", from: directory)
                return self.loadModule(path)
            } catch let failure as ModFailure {
                self.raise(failure, in: context)
                return nil
            } catch {
                self.raise(ModFailure(message: "\(error)"), in: context)
                return nil
            }
        }
        return JSValue(object: unsafeBitCast(block, to: AnyObject.self), in: context)
    }

    /// The path, relative to the mod folder, that `specifier` names from a module in `directory`. Only a
    /// relative `.ts` file of the mod's code (`ModCode`) can be imported: not one outside the folder, in a
    /// hidden path or in `node_modules`, and not one that is not in the snapshot.
    private func resolve(_ specifier: String, from directory: String) throws -> String {
        func refuse(_ why: String) -> ModFailure { ModFailure(message: #"import "\#(specifier)" refused: \#(why)"#) }
        guard specifier.hasPrefix("./") || specifier.hasPrefix("../") else {
            throw refuse("a mod can import only relative files inside its own folder")
        }
        let base = directory.isEmpty ? folder : folder.appendingPathComponent(directory)
        let target = base.appendingPathComponent(specifier).standardizedFileURL
        guard specifier.hasSuffix(".ts") || (specifier as NSString).pathExtension.isEmpty else {
            throw refuse("only .ts files can be imported")
        }
        guard target.path.hasPrefix(folder.path + "/") else { throw refuse("it is outside the mod folder") }
        let inside = String(target.path.dropFirst(folder.path.count + 1))
        guard !ModCode.isExcluded(path: inside) else {
            throw refuse("a hidden file or folder, or node_modules, is not part of a mod's code")
        }
        let candidates = specifier.hasSuffix(".ts") ? [inside] : [inside + ".ts", inside + "/index.ts"]
        if let found = candidates.first(where: { snapshot.files[$0] != nil }) { return found }
        throw ModFailure(message: #"cannot find "\#(specifier)""#)
    }

    /// `console.log` and friends write to the system log, tagged with the mod.
    private func installConsole(in context: JSContext) {
        let console = JSValue(newObjectIn: context)!
        for level in ["log", "info", "warn", "error", "debug"] {
            let block: @convention(block) () -> Void = { [name] in
                let parts = (JSContext.currentArguments() as? [JSValue] ?? []).map { $0.toString() ?? "" }
                NSLog("[linkC mod %@] %@: %@", name, level, parts.joined(separator: " "))
            }
            console.setValue(unsafeBitCast(block, to: AnyObject.self), forProperty: level)
        }
        context.setObject(console, forKeyedSubscript: "console" as NSString)
    }

    // MARK: - Helpers for `$`

    /// Whether `value` is a function: `typeof`, so that `{ call: {} }` is not taken for one.
    func isFunction(_ value: JSValue) -> Bool {
        typeOf?.call(withArguments: [value])?.toString() == "function"
    }

    /// Throws `message` into the JavaScript that is running. Errors for a file other than the running
    /// one carry the file and line, which `failure(from:)` prefers.
    func raise(_ failure: ModFailure, in context: JSContext) {
        let error = JSValue(newErrorFromMessage: failure.message, in: context)
        if let file = failure.file {
            error?.setValue(file, forProperty: "modFile")
            if let line = failure.line { error?.setValue(line, forProperty: "modLine") }
        }
        context.exception = error
    }

    /// A permission check, for the one place `$` makes them.
    func require(_ permission: ModPermission) throws {
        guard manifest.permissions.contains(permission) else {
            throw ModAPIError(message: #"permission "\#(permission.rawValue)" not declared in mod.json"#)
        }
    }

    /// The most toasts, and the most sounds, one call hands the host: more than a mod may show in ten seconds. A loop
    /// can raise a hundred thousand in 250 ms, and only a count of the rest goes to the main thread.
    static let saidLimit = 10

    func toast(_ toast: ModToast) {
        toasts += 1
        if toasts > Self.saidLimit { result.unsaid += 1 } else { result.said.append(.toast(toast)) }
    }

    func play(sound name: String) {
        sounds += 1
        if sounds > Self.saidLimit { result.unsaid += 1 } else { result.said.append(.sound(name)) }
    }

    /// Gives `shortcut` to the mod, or says who has it: another command of its own, linkC, or another mod.
    func claim(_ shortcut: ModShortcut) throws -> String? {
        if registrations.commands.contains(where: { $0.info.shortcut == shortcut }) { return "mod \(name)" }
        let claim = links.claimShortcut
        return try onMain { claim(shortcut) }
    }

    func add(listener: ModRegistrations.Listener) {
        registrations.listeners.append(listener)
        registrationsChanged = true
    }

    func add(command: ModRegistrations.Command) {
        registrations.commands.append(command)
        registrationsChanged = true
    }

    /// The mod has one page, so the canvas shows it once.
    func showPageInCanvas(title: String) throws {
        guard registrations.canvasPage == nil else { throw ModAPIError(message: "$.canvas.web: the canvas already shows this mod's page") }
        registrations.canvasPage = title
        registrationsChanged = true
    }

    /// Registers a surface. At most `surfaceLimit` of one kind, and each id once per kind.
    func add(surface: ModRegistrations.Surface) throws {
        let same = registrations.surfaces.filter { $0.kind == surface.kind }
        guard !same.contains(where: { $0.id == surface.id }) else {
            throw ModAPIError(message: #"\#(surface.kind.rawValue) "\#(surface.id)" is already added"#)
        }
        guard same.count < Self.surfaceLimit else {
            throw ModAPIError(message: "a mod may add at most \(Self.surfaceLimit) of one kind of surface")
        }
        registrations.surfaces.append(surface)
        registrationsChanged = true
        result.needsRender = true
    }

    /// Registers a theme: each name once per mod, and at most `themeLimit`.
    func add(theme: ModTheme) throws {
        guard !registrations.themes.contains(where: { $0.name == theme.name }) else {
            throw ModAPIError(message: #"theme "\#(theme.name)" is already defined"#)
        }
        guard registrations.themes.count < Self.themeLimit else {
            throw ModAPIError(message: "$.theme.define: a mod may define at most \(Self.themeLimit) themes")
        }
        registrations.themes.append(theme)
        registrationsChanged = true
    }

    /// A call with an effect (a refresh, a store write, a message, a sound) is not allowed inside a render.
    func requireNotRendering(call: String) throws {
        guard !rendering else { throw ModAPIError(message: "a render must be pure: \(call) is not allowed inside it") }
    }

    /// `$.ui.refresh()`, or a store write: draw the mod again, soon. Not from inside a render.
    func requestRefresh(call: String) throws {
        try requireNotRendering(call: call)
        result.needsRender = true
    }

    func storeValue(_ key: String) throws -> JSValue? {
        try store.get(key).flatMap(toJS)
    }

    func setStoreValue(_ key: String, _ value: JSONValue) throws {
        try requireNotRendering(call: "$.store.set")
        try store.set(key, value)
        result.needsRender = true
    }

    func toJS(_ json: JSONValue) -> JSValue? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let parse, let data = try? encoder.encode(json), let text = String(data: data, encoding: .utf8) else { return nil }
        return parse.call(withArguments: [text])
    }

    /// `value` as JSON, or a `ModAPIError` saying `call` was given something that is not.
    func json(from value: JSValue, call: String) throws -> JSONValue {
        guard let decoded = try? JSONDecoder().decode(JSONValue.self, from: Data(jsonText(from: value, call: call).utf8)) else {
            throw ModAPIError(message: "\(call): the value is not JSON")
        }
        return decoded
    }

    /// The value as the mod's own `JSON.stringify` writes it.
    func jsonText(from value: JSValue, call: String) throws -> String {
        guard let stringify, let context else { throw ModAPIError(message: "the mod is not running") }
        let text = stringify.call(withArguments: [value])
        if let exception = context.exception {
            context.exception = nil
            throw ModAPIError(message: "\(call): the value is not JSON (\(exception.forProperty("message")?.toString() ?? "unreadable"))")
        }
        guard let text, text.isString, let json = text.toString() else {
            throw ModAPIError(message: "\(call): the value is not JSON")
        }
        return json
    }
}
