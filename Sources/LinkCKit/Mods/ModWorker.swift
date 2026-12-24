import Foundation
import os

/// One entry into a mod: what a `ModLane` hands its `ModWorker`.
enum ModCall: Sendable {
    /// Loads `index.ts` and calls its `register`: the first call.
    case register
    case render
    case event(ModEvent)
    case command(String)
    case click(ModActionID)
    /// A folder watched with `$.fs.watch` changed, by the watch's token.
    case watch(Int)
    /// Reads the posts that came since the last look, without calling the mod.
    case findPosts
    case post(ModPost)
    /// A `$.http.fetch` or `$.exec` ended.
    case settle(Int, Result<JSONValue, ModFailure>)
    /// Calls the mod's `unregister`, when it has one: the last call.
    case unregister

    /// How the log names the call when it was slow; nil for those it does not time.
    var timedAs: String? {
        switch self {
        case .register, .findPosts, .unregister: return nil
        case .render: return "a render"
        case .event(let event): return "a \(event.name.rawValue) handler"
        case .command(let id): return "the command \(id)"
        case .click: return "a click"
        case .watch: return "a $.fs.watch handler"
        case .post: return "a $.data handler"
        case .settle: return "a promise callback"
        }
    }
}

/// Whether a call into a mod still counts. The host revokes it when the mod is turned off, reloaded or fails: every
/// `$` call the mod makes from then on throws, and what it did so far is dropped with its result.
final class ModCallToken: Sendable {
    private let revoked = OSAllocatedUnfairLock(initialState: false)

    var isRevoked: Bool { revoked.withLock { $0 } }

    func revoke() { revoked.withLock { $0 = true } }
}

/// What a mod has registered, as far as the main actor needs to know it.
struct ModRegistered: Sendable {
    var events: Set<ModEventName> = []
    var commands: [ModCommandInfo] = []
    var themes: [ModTheme] = []
    /// One badge per session, in the order the mod first labelled each.
    var labels: [(session: String, badge: ModBadge)] = []
    var hasSurfaces = false
    /// The title of the canvas section that shows the mod's web page; nil when it asked for none.
    var canvasPage: String?
}

/// What a call into a mod came to. It is applied on the main actor, all at once, when the call has ended, and only
/// while the mod still runs.
struct ModCallResult: Sendable {
    /// Something the mod wants heard or seen.
    enum Said: Sendable {
        case toast(ModToast)
        /// A system sound by name, one of `ModSounds.names`.
        case sound(String)
        /// A post that could not be read: said, and skipped.
        case postProblem(ModFailure)
    }

    var said: [Said] = []
    /// How many toasts and sounds were left out of `said`: far over what the host would let through.
    var unsaid = 0
    /// The mod asked to be drawn again (`$.ui.refresh()`, a store write).
    var needsRender = false
    /// What is registered now; nil when the call changed nothing.
    var registered: ModRegistered?
    /// The JSON the call published last to the mod's web page.
    var webData: String?
    /// Every file the page may load, when the call added one.
    var webMedia: [String: ModWebMedia]?
    /// What the mod's surfaces drew, for `.render`.
    var surfaces: [ModSurface]?
    /// The posts found, oldest first, for `.findPosts`.
    var posts: [ModPost] = []
    /// The click was on an element drawn over since.
    var clickMissed = false
    /// How long the mod took, without the time it waited for the main actor.
    var took: Duration = .zero
    var failure: ModFailure?
}

/// One mod's JavaScript, on a thread of its own: no mod holds up linkC or another mod. The actor is what keeps
/// `ModRuntime`, and every JavaScript value in it, on that thread; only plain data goes in and out.
actor ModWorker {
    private let thread: ModThread
    private let make: @Sendable () throws -> ModRuntime
    private var runtime: ModRuntime?

    nonisolated var unownedExecutor: UnownedSerialExecutor { thread.asUnownedSerialExecutor() }

    /// `make` builds the mod's runtime, on the mod's thread, for its first call.
    init(name: String, make: @escaping @Sendable () throws -> ModRuntime) {
        thread = ModThread(name: "linkC mod \(name)")
        self.make = make
    }

    /// Makes one call into the mod. Never suspends, so calls run whole and in order.
    func run(_ call: ModCall, _ token: ModCallToken) -> ModCallResult {
        let clock = ContinuousClock()
        let started = clock.now
        var failure: ModFailure?
        do {
            if case .register = call { runtime = try make() }
            guard let runtime else { throw ModFailure(message: "the mod is not running") }
            runtime.begin(token)
            try runtime.make(call)
        } catch {
            failure = error as? ModFailure ?? ModFailure(message: "\(error)")
        }
        var result = runtime?.takeResult() ?? ModCallResult()
        result.failure = failure
        result.took = started.duration(to: clock.now) - result.took
        return result
    }

    /// Ends the mod: its `unregister` when it is to be called, and then nothing of it is left to run.
    func end(callingUnregister: Bool) -> ModCallResult {
        guard runtime != nil else { return ModCallResult() }
        let result = callingUnregister ? run(.unregister, ModCallToken()) : ModCallResult()
        runtime?.dispose()
        runtime = nil
        return result
    }
}
