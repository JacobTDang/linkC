import Foundation

/// A running `agent-browser mcp`, one JSON-RPC message per line on its stdin and stdout.
public protocol AgentBrowserChild: AnyObject {
    func send(_ line: Data)
    /// Stops it. Its exit is still reported, and the proxy ignores it.
    func stop()
}

/// Starts `agent-browser mcp` on a browser's DevTools port, pinned to its own tab.
public protocol AgentBrowserSpawning {
    /// `onLine` gets each line it writes, `onExit` its status and the last lines of its stderr, both on
    /// the proxy's queue.
    func spawn(port: Int, sessionName: String, onLine: @escaping @Sendable (Data) -> Void,
               onExit: @escaping @Sendable (Int32, String) -> Void) throws -> any AgentBrowserChild
}

/// What the server does to close its own tab when the agent closes it.
public struct BrowserTabCloser {
    /// The tab agent-browser has the session pinned to; nil when it never opened one.
    public var pinnedTarget: (String) -> String?
    /// `agent-browser --session <name> close`.
    public var closeSession: (String) throws -> Void
    /// Closes a tab through the browser's DevTools port.
    public var closeTarget: (String, Int) throws -> Void

    public init(pinnedTarget: @escaping (String) -> String?, closeSession: @escaping (String) throws -> Void,
                closeTarget: @escaping (String, Int) throws -> Void) {
        self.pinnedTarget = pinnedTarget
        self.closeSession = closeSession
        self.closeTarget = closeTarget
    }
}

/// The `linkc-browser` MCP server (`linkc-mcp --browser`). It finds its repository's browser through the
/// browser file linkC keeps, runs `agent-browser mcp` against it, and forwards `tools/list` and
/// `tools/call` to it unchanged. With no browser it lists no tools and says how to add one. Each time the
/// tools come or go it tells the agent with `notifications/tools/list_changed`.
///
/// Not thread-safe: every call, and every callback of its children, comes on one serial queue.
public final class BrowserMCPProxy: @unchecked Sendable {
    public static let noBrowserMessage = "No browser in this project. Add one from + → Browser in linkC."
    static let handshakeID = "linkc-browser-initialize"
    /// How long agent-browser has to answer the handshake before it is taken for stuck.
    static let handshakeTimeout: TimeInterval = 20

    private enum State {
        /// No browser file. `problem` says why when the file could not be read.
        case none(problem: String?)
        /// agent-browser is starting: its handshake has not been answered.
        case starting(port: Int, child: any AgentBrowserChild)
        case ready(port: Int, child: any AgentBrowserChild)
        /// agent-browser exited by itself, or could not start; the next request is told.
        case crashed(port: Int, message: String)
        /// The browser is there and agent-browser is not running: the next request starts it.
        case idle(port: Int)

        var port: Int? {
            switch self {
            case .none: return nil
            case .starting(let port, _), .ready(let port, _), .crashed(let port, _), .idle(let port): return port
            }
        }

        var child: (any AgentBrowserChild)? {
            switch self {
            case .starting(_, let child), .ready(_, let child): return child
            default: return nil
            }
        }
    }

    public let sessionName: String
    private let spawner: any AgentBrowserSpawning
    private let closer: BrowserTabCloser
    private let send: (Data) -> Void
    private let log: (String) -> Void
    /// Runs work on the proxy's queue after a delay.
    private let after: (TimeInterval, @escaping @Sendable () -> Void) -> Void

    private var state: State = .none(problem: nil)
    /// Bumped whenever a child is started or stopped, so a stopped child's late lines and exit are ignored.
    private var generation = 0
    /// Agent requests held until agent-browser has answered its handshake.
    private var pending: [[String: Any]] = []
    /// Requests forwarded to agent-browser and not yet answered, by their id's JSON text.
    private var inFlight: [String: [String: Any]] = [:]
    private var clientInitialized = false
    /// Tell the agent the tools changed once agent-browser is ready.
    private var announceWhenReady = false
    private var protocolVersion = "2024-11-05"
    /// Whether agent-browser was started for this session since its session was last closed. With none
    /// there is no session to close, and when agent-browser is not installed the close can only fail.
    private var agentBrowserStarted = false

    /// `after` runs its work on the queue every other call comes on.
    public init(sessionName: String, spawner: any AgentBrowserSpawning, closer: BrowserTabCloser,
                log: @escaping (String) -> Void,
                after: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void,
                send: @escaping (Data) -> Void) {
        self.sessionName = sessionName
        self.spawner = spawner
        self.closer = closer
        self.log = log
        self.after = after
        self.send = send
    }

    /// `linkc-<LINKC_SESSION>` in a linkC session, else `linkc-<pid>`.
    public static func sessionName(environment: [String: String], pid: Int32) -> String {
        if let session = environment["LINKC_SESSION"], !session.isEmpty { return "linkc-\(session)" }
        return "linkc-\(pid)"
    }

    // MARK: - The browser file

    /// What the repository's browser file says now: nil when there is none.
    public func browserFile(_ file: Result<BrowserFile?, any Error>) {
        let wanted: Int?
        var problem: String?
        switch file {
        case .success(let browser): wanted = browser?.port
        case .failure(let error):
            wanted = nil
            problem = "linkC's browser file for this project cannot be used — \(error.localizedDescription)"
        }
        let current = state.port
        guard wanted != current else {
            if case .none = state { state = .none(problem: problem) }
            return
        }
        if current != nil {
            stopChild(failing: wanted == nil
                ? "The browser was closed in linkC, so this call did not finish."
                : "The browser restarted on another port, so this call did not finish.")
        }
        guard let wanted else {
            state = .none(problem: problem)
            announce()
            // agent-browser keeps the session's daemon for an hour after its last call otherwise.
            if current != nil, let failed = closeSessionIfStarted() { log(failed) }
            return
        }
        announceWhenReady = clientInitialized
        start(port: wanted)
    }

    // MARK: - The agent

    /// One message from the agent.
    public func receive(_ line: Data) {
        let message: [String: Any]
        do {
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                return reply(error: -32600, "linkc-browser takes one JSON-RPC object per line", id: NSNull())
            }
            message = object
        } catch {
            return reply(error: -32700, "linkc-browser could not parse that line — \(error.localizedDescription)", id: NSNull())
        }
        guard let method = message["method"] as? String else {
            // The agent's answer to a request agent-browser made.
            if case .ready(_, let child) = state {
                child.send(line)
            } else {
                log("dropped an answer from the agent: agent-browser is not running")
            }
            return
        }
        let id = message["id"]
        switch method {
        case "initialize":
            if let version = (message["params"] as? [String: Any])?["protocolVersion"] as? String { protocolVersion = version }
            reply(result: ["protocolVersion": protocolVersion, "capabilities": ["tools": ["listChanged": true]],
                           "serverInfo": ["name": MCPRegistrar.browserServerName, "version": "1.0"]], id: id ?? NSNull())
        case "notifications/initialized":
            clientInitialized = true
        case "ping":
            reply(result: [:], id: id ?? NSNull())
        case "tools/list", "tools/call":
            handleTool(message)
        default:
            if let id {
                reply(error: -32601, "linkc-browser has no method \(method)", id: id)
            } else if case .ready(_, let child) = state {
                child.send(line)
            }
        }
    }

    private func handleTool(_ message: [String: Any]) {
        switch state {
        case .none(let problem):
            if message["method"] as? String == "tools/list" {
                reply(result: ["tools": [Any]()], id: message["id"] ?? NSNull())
            } else {
                fail(message, problem ?? Self.noBrowserMessage)
            }
        case .crashed(let port, let reason):
            state = .idle(port: port)
            fail(message, reason)
        case .idle(let port):
            start(port: port)
            handleTool(message)
        case .starting:
            pending.append(message)
        case .ready(_, let child):
            forward(message, to: child)
        }
    }

    private func forward(_ message: [String: Any], to child: any AgentBrowserChild) {
        if let id = message["id"] { inFlight[Self.key(id)] = message }
        do {
            child.send(try JSONSerialization.data(withJSONObject: message))
        } catch {
            fail(message, "linkc-browser could not forward the request — \(error.localizedDescription)")
        }
    }

    // MARK: - agent-browser

    private func start(port: Int) {
        generation += 1
        let mine = generation
        do {
            let child = try spawner.spawn(
                port: port, sessionName: sessionName,
                onLine: { [weak self] line in self?.childLine(line, generation: mine) },
                onExit: { [weak self] status, stderr in self?.childExited(status: status, stderr: stderr, generation: mine) })
            agentBrowserStarted = true
            state = .starting(port: port, child: child)
            after(Self.handshakeTimeout) { [weak self] in self?.handshakeTimedOut(generation: mine) }
            child.send(try JSONSerialization.data(withJSONObject: [
                "jsonrpc": "2.0", "id": Self.handshakeID, "method": "initialize",
                "params": ["protocolVersion": protocolVersion, "capabilities": [String: Any](),
                           "clientInfo": ["name": MCPRegistrar.browserServerName, "version": "1.0"]],
            ] as [String: Any]))
        } catch {
            let reason = "agent-browser could not start — \(error.localizedDescription)"
            log(reason)
            state = .crashed(port: port, message: reason)
            failWaiting(reason)
            announceOwedChange()
        }
    }

    private func handshakeTimedOut(generation: Int) {
        guard generation == self.generation, case .starting(let port, let child) = state else { return }
        crash(port: port, stopping: child,
              reason: "agent-browser did not answer linkC's handshake within \(Int(Self.handshakeTimeout)) seconds, so it was stopped.")
    }

    private func childLine(_ line: Data, generation: Int) {
        guard generation == self.generation, let child = state.child, let port = state.port else { return }
        let message: [String: Any]
        do {
            guard let object = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                return log("agent-browser wrote a line that is not a JSON object: \(String(decoding: line.prefix(300), as: UTF8.self))")
            }
            message = object
        } catch {
            return log("agent-browser wrote a line that is not JSON: \(String(decoding: line.prefix(300), as: UTF8.self))")
        }
        if message["id"] as? String == Self.handshakeID {
            if let error = message["error"] {
                crash(port: port, stopping: child, reason: "agent-browser refused linkC's handshake: \(error)")
                return
            }
            do {
                child.send(try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "method": "notifications/initialized"]))
            } catch {
                log("could not tell agent-browser the handshake is done — \(error.localizedDescription)")
            }
            state = .ready(port: port, child: child)
            let waiting = pending
            pending = []
            for message in waiting { forward(message, to: child) }
            announceOwedChange()
            return
        }
        if message["method"] == nil, let id = message["id"] { inFlight.removeValue(forKey: Self.key(id)) }
        send(line)
    }

    private func childExited(status: Int32, stderr: String, generation: Int) {
        guard generation == self.generation, let port = state.port, state.child != nil else { return }
        let said = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        crash(port: port, stopping: nil, reason: "agent-browser exited with status \(status)" + (said.isEmpty ? "." : ": \(said)"))
    }

    /// agent-browser is gone, or stopped as stuck: `reason` is logged and answers what waited for it.
    private func crash(port: Int, stopping child: (any AgentBrowserChild)?, reason: String) {
        generation += 1
        child?.stop()
        log(reason)
        let told = failWaiting(reason)
        // Told already through the requests it failed; otherwise the next request is.
        state = told ? .idle(port: port) : .crashed(port: port, message: reason)
        announceOwedChange()
    }

    /// The browser came while the agent was connected, and agent-browser is ready or will not be: the
    /// agent is told the tools changed, so its next request lists them or names why there are none. A
    /// start the agent's own request asked for is answered through that request instead.
    private func announceOwedChange() {
        guard announceWhenReady else { return }
        announceWhenReady = false
        announce()
    }

    private func stopChild(failing reason: String) {
        generation += 1
        state.child?.stop()
        failWaiting(reason)
    }

    /// Fails every request held or in flight with `reason`; true when there was one.
    @discardableResult
    private func failWaiting(_ reason: String) -> Bool {
        let waiting = pending + inFlight.values
        pending = []
        inFlight = [:]
        for message in waiting { fail(message, reason) }
        return !waiting.isEmpty
    }

    // MARK: - Ending

    /// The agent closed the server: stops agent-browser, closes its session, then the tab it pinned this
    /// session to (`agent-browser --session <name> close` leaves it open). Returns what could not be done.
    public func end() -> [String] {
        guard let port = state.port else { return [] }
        generation += 1
        state.child?.stop()
        // Read before the close, which forgets it.
        let pinned = closer.pinnedTarget(sessionName)
        var problems: [String] = []
        if let problem = closeSessionIfStarted() { problems.append(problem) }
        guard let tab = pinned else { return problems }
        do {
            try closer.closeTarget(tab, port)
        } catch {
            problems.append("could not close tab \(tab) on port \(port) — \(error.localizedDescription)")
        }
        return problems
    }

    /// Closes agent-browser's session, when agent-browser was started for it; returns what went wrong.
    private func closeSessionIfStarted() -> String? {
        guard agentBrowserStarted else { return nil }
        do {
            try closer.closeSession(sessionName)
            agentBrowserStarted = false
            return nil
        } catch {
            return "agent-browser could not close session \(sessionName) — \(error.localizedDescription)"
        }
    }

    // MARK: - Writing

    private func announce() {
        guard clientInitialized else { return }
        write(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
    }

    /// Answers a request that cannot be served: a tool call with an error result the agent shows, any
    /// other request with a JSON-RPC error.
    private func fail(_ message: [String: Any], _ reason: String) {
        guard let id = message["id"] else { return }
        if message["method"] as? String == "tools/call" {
            reply(result: ["content": [["type": "text", "text": reason]], "isError": true], id: id)
        } else {
            reply(error: -32000, reason, id: id)
        }
    }

    private func reply(result: [String: Any], id: Any) {
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func reply(error code: Int, _ message: String, id: Any) {
        write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func write(_ object: [String: Any]) {
        do {
            send(try JSONSerialization.data(withJSONObject: object))
        } catch {
            log("could not write a reply — \(error.localizedDescription)")
        }
    }

    private static func key(_ id: Any) -> String {
        if let text = id as? String { return "s:" + text }
        return "n:\(id)"
    }
}
