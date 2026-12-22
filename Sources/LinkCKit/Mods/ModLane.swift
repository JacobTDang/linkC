import Foundation

/// One running mod as the main actor sees it: its worker, what it has registered, and the calls waiting for it. The
/// host makes the calls one after another, and applies what each came to before it makes the next: so a mod hears
/// things in order, and a render sees the state the handler before it left.
@MainActor
final class ModLane {
    enum Phase {
        /// Its `register` and first renders run. What happens meanwhile waits for it.
        case starting
        case on
        case closed
    }

    let id: ModID
    private(set) var phase = Phase.starting
    var worker: ModWorker?
    var registered = ModRegistered()
    /// The shortcuts its commands have: taken as the mod asks for them, before the call it asks in has ended.
    var shortcuts: Set<ModShortcut> = []
    /// What its web page has, for a page made after it was published.
    var webData: String?
    var webMedia: [String: ModWebMedia] = [:]
    /// The task making the calls that wait, while there are any.
    var pump: Task<Void, Never>?

    private var folderWatches: [any ModFolderWatching] = []
    /// What the user asked for, clicks and commands: they go before what is only news.
    private var asked: [ModCall] = []
    private var waiting: [ModCall] = []
    private var needsRender = false
    private var waitingEvents = 0
    private var overflowed = false
    private var inProgress: ModCallToken?

    init(id: ModID) { self.id = id }

    var hasWork: Bool { !asked.isEmpty || !waiting.isEmpty || (needsRender && registered.hasSurfaces) }

    // MARK: - What waits

    func add(click: ModActionID) { asked.append(.click(click)) }

    func add(command: String) { asked.append(.command(command)) }

    /// Adds `event`, at the cost of the oldest one when `limit` are waiting already. True when that happened for the
    /// first time since the queue was last empty: one note for a burst, not one for each event dropped.
    func add(_ event: ModEvent, limit: Int) -> Bool {
        var isNews = false
        if waitingEvents >= limit, let oldest = waiting.firstIndex(where: { if case .event = $0 { true } else { false } }) {
            waiting.remove(at: oldest)
            waitingEvents -= 1
            isNews = !overflowed
            overflowed = true
        }
        waiting.append(.event(event))
        waitingEvents += 1
        return isNews
    }

    /// A watched folder changed. One call waiting for this watch is enough: it runs after every change so far, and
    /// its handler is not told what changed.
    func add(watch token: Int) {
        let isWaiting = waiting.contains { if case .watch(token) = $0 { true } else { false } }
        if !isWaiting { waiting.append(.watch(token)) }
    }

    /// Something came to the mod's post folder. One look waiting finds everything there.
    func addPostSearch() {
        let isWaiting = waiting.contains { if case .findPosts = $0 { true } else { false } }
        if !isWaiting { waiting.append(.findPosts) }
    }

    /// The posts a look found, before anything that came after it.
    func add(posts: [ModPost]) { waiting.insert(contentsOf: posts.map(ModCall.post), at: 0) }

    func add(settling token: Int, _ outcome: Result<JSONValue, ModFailure>) { waiting.append(.settle(token, outcome)) }

    /// Asked twice before it is drawn, a mod is drawn once.
    func addRender() { needsRender = true }

    /// What to call next: what the user asked for, then a render if one is due, then the oldest of the rest.
    func next() -> ModCall? {
        if !asked.isEmpty { return asked.removeFirst() }
        if needsRender, registered.hasSurfaces { return .render }
        guard !waiting.isEmpty else { return nil }
        let call = waiting.removeFirst()
        if case .event = call {
            waitingEvents -= 1
            if waitingEvents == 0 { overflowed = false }
        }
        return call
    }

    // MARK: - Calling

    /// Makes `call` on the mod's own thread. The result is not to be used once `phase` is `closed`.
    func run(_ call: ModCall) async -> ModCallResult {
        guard let worker, phase != .closed else { return ModCallResult() }
        let token = ModCallToken()
        inProgress = token
        // A refresh asked for from here on is for the next render.
        if case .render = call { needsRender = false }
        let result = await worker.run(call, token)
        if inProgress === token { inProgress = nil }
        return result
    }

    /// The mod has started. Events were kept for it before it was known which it listens for.
    func open() {
        phase = .on
        waiting.removeAll { if case .event(let event) = $0 { !registered.events.contains(event.name) } else { false } }
        waitingEvents = waiting.count { if case .event = $0 { true } else { false } }
    }

    func keep(_ watch: any ModFolderWatching) { folderWatches.append(watch) }

    /// From here on nothing the mod is doing, or was about to do, has any effect. The task it returns ends the mod on
    /// its own thread, once the call in progress has returned; it does not need the main actor to run.
    /// `unregister` is called unless the mod failed, or never finished starting.
    func close(callingUnregister: Bool) -> Task<ModCallResult, Never> {
        let callingUnregister = callingUnregister && phase == .on
        phase = .closed
        inProgress?.revoke()
        for watch in folderWatches { watch.stop() }
        folderWatches = []
        asked = []
        waiting = []
        let worker = worker
        return Task.detached(priority: .userInitiated) { await worker?.end(callingUnregister: callingUnregister) ?? ModCallResult() }
    }
}
