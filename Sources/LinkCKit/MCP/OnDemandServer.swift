import Foundation

/// A running tool server, one JSON-RPC message per line on its stdin and stdout.
protocol OnDemandChild: AnyObject {
    func send(_ line: Data) throws
    /// Stops it. Its exit is still reported, and the proxy ignores it.
    func stop()
}

/// What a tool server says of itself before any tool is called: its answer to `initialize` and its lists.
struct ServerCard: Equatable {
    /// The protocol version the agent asked for; the answer holds for that one only.
    var requestedVersion: String
    var hello: [String: Any]
    /// The results of the list requests, by method.
    var lists: [String: [String: Any]]

    static func == (a: ServerCard, b: ServerCard) -> Bool {
        a.requestedVersion == b.requestedVersion && a.hello as NSDictionary == b.hello as NSDictionary
            && a.lists as NSDictionary == b.lists as NSDictionary
    }
}

/// Stands in for one of the user's tool servers (`linkc-mcp --on-demand`). It answers the agent's greeting and
/// lists from the server's saved card and starts the server itself at the first request the card cannot answer,
/// which is nearly always a tool call. From then on it passes every message through, and the server runs until
/// the session ends. With no card yet it runs the server at once, saves what it says, and puts it away when
/// nothing has been called for a while.
///
/// Each session still gets a server of its own, in its own folder and environment, so nothing is shared.
/// Not thread-safe: every call, and every callback of its child, comes on one serial queue.
final class OnDemandServer: @unchecked Sendable {
    /// How long a server started only to hear its lists stays without a call.
    static let quietPeriod: TimeInterval = 30
    /// How long a server has to answer the greeting. The agent times its own connection only, and the proxy has
    /// answered that already.
    static let greetingTimeout: TimeInterval = 60

    /// The list requests a card answers, and what tells the agent that one changed.
    private static let listChanges = [
        "tools/list": "notifications/tools/list_changed",
        "prompts/list": "notifications/prompts/list_changed",
        "resources/list": "notifications/resources/list_changed",
        "resources/templates/list": "notifications/resources/list_changed",
    ]
    private static let ownIDPrefix = "linkc-on-demand-"
    private static let greetingID = ownIDPrefix + "initialize"

    private enum State {
        /// The server is not running; the card answers.
        case away
        /// The server was started for a waiting request and has not answered the greeting.
        case starting(any OnDemandChild)
        /// Everything passes through.
        case running(any OnDemandChild)

        var child: (any OnDemandChild)? {
            switch self {
            case .away: return nil
            case .starting(let child), .running(let child): return child
            }
        }
    }

    typealias Start = (_ onLine: @escaping @Sendable (Data) -> Void,
                       _ onExit: @escaping @Sendable (Int32) -> Void) throws -> any OnDemandChild

    private let start: Start
    /// Keeps the card for the next session; nil forgets the one kept.
    private let save: (ServerCard?) -> Void
    /// Ends the proxy: the agent sees its server end, as it would without the proxy.
    private let finish: (Int32) -> Void
    private let send: (Data) -> Void
    private let log: (String) -> Void
    private let after: (TimeInterval, @escaping @Sendable () -> Void) -> Void

    private var card: ServerCard?
    private var state = State.away
    /// Bumped whenever a child is started or stopped, so a stopped child's late lines and exit are ignored.
    private var generation = 0
    /// Bumped by every message that puts off putting the server away.
    private var activity = 0
    /// The agent's `initialize` parameters, which the server is greeted with whenever it starts.
    private var greeting: [String: Any] = [:]
    /// Requests held until the server has answered the greeting.
    private var waiting: [[String: Any]] = []
    /// The method of each of the agent's requests the server has not answered, by its id's JSON text.
    private var unanswered: [String: (id: Any, method: String)] = [:]
    /// Something was asked that only the running server can know, such as a tool call: it may hold state now.
    private var used = false
    /// Its lists come in pages or change by themselves, so no card can stand in for it.
    private var uncacheable = false {
        didSet { if uncacheable, !oldValue { save(nil) } }
    }

    init(card: ServerCard?, start: @escaping Start, save: @escaping (ServerCard?) -> Void,
         finish: @escaping (Int32) -> Void, send: @escaping (Data) -> Void, log: @escaping (String) -> Void,
         after: @escaping (TimeInterval, @escaping @Sendable () -> Void) -> Void) {
        self.card = card
        self.start = start
        self.save = save
        self.finish = finish
        self.send = send
        self.log = log
        self.after = after
    }

    // MARK: - The agent

    /// One message from the agent.
    func receive(_ line: Data) {
        guard let message = parse(line, from: "the agent") else { return }
        guard let method = message["method"] as? String else {
            // The agent's answer to a request the server made.
            if let child = state.child { pass(message, to: child) }
            return
        }
        // Claude first tries the protocol of 2026, which has no greeting to answer from a card, and greets a server
        // that does not know it. Every server that also takes the greeting works as before.
        if method == "server/discover", let id = message["id"] {
            return write(["jsonrpc": "2.0", "id": id,
                          "error": ["code": -32601, "message": "Method not found: \(method)"] as [String: Any]])
        }
        if method == "initialize" { greeting = message["params"] as? [String: Any] ?? [:] }
        switch state {
        case .running(let child): pass(message, to: child)
        case .starting: if message["id"] != nil { waiting.append(message) }
        case .away: answerAlone(method, message)
        }
    }

    /// The agent is gone.
    func end() {
        generation += 1
        state.child?.stop()
        state = .away
    }

    /// The user closed the server in linkC's Settings. The agent keeps its connection, and the next call starts the
    /// server again.
    func close() {
        guard let child = state.child else { return }
        generation += 1
        state = .away
        used = false
        child.stop()
        refuseOpenRequests("the server was closed from linkC; its next call starts it again")
    }

    private func answerAlone(_ method: String, _ message: [String: Any]) {
        // The server is greeted when it starts, and nothing the agent said before that concerns it.
        guard let id = message["id"] else { return }
        if method == "initialize" {
            guard let card, card.requestedVersion == greeting["protocolVersion"] as? String else {
                card = nil
                guard let child = launch() else { return }
                state = .running(child)
                return pass(message, to: child)
            }
            return write(["jsonrpc": "2.0", "id": id, "result": Self.announcingChanges(card.hello)])
        }
        if method == "ping" { return write(["jsonrpc": "2.0", "id": id, "result": [String: Any]()]) }
        if let list = card?.lists[method], !Self.isLaterPage(message) {
            return write(["jsonrpc": "2.0", "id": id, "result": list])
        }
        waiting.append(message)
        guard let child = launch() else { return }
        state = .starting(child)
        tell(child, ["jsonrpc": "2.0", "id": Self.greetingID, "method": "initialize", "params": greeting])
        let mine = generation
        after(Self.greetingTimeout) { [weak self] in
            guard let self, mine == generation, case .starting(let child) = state else { return }
            generation += 1
            child.stop()
            fail("the server did not answer within \(Int(Self.greetingTimeout)) seconds of starting", status: 1)
        }
    }

    /// Sends one of the agent's messages to the server.
    private func pass(_ message: [String: Any], to child: any OnDemandChild) {
        if let method = message["method"] as? String, let id = message["id"] {
            unanswered[Self.key(id)] = (id, method)
            activity += 1
            if method != "initialize", method != "ping", Self.listChanges[method] == nil { used = true }
            if Self.isLaterPage(message) { uncacheable = true }
        }
        tell(child, message)
    }

    // MARK: - The server

    private func launch() -> (any OnDemandChild)? {
        generation += 1
        let mine = generation
        do {
            return try start({ [weak self] line in self?.serverSaid(line, generation: mine) },
                             { [weak self] status in self?.serverEnded(status, generation: mine) })
        } catch {
            fail("the server could not start — \(error.localizedDescription)", status: 1)
            return nil
        }
    }

    private func serverSaid(_ line: Data, generation: Int) {
        guard generation == self.generation, let child = state.child else { return }
        guard let message = parse(line, from: "the server") else { return }
        if let method = message["method"] as? String {
            if Self.listChanges.values.contains(method) { uncacheable = true }
            return send(line)
        }
        guard let id = message["id"] else { return send(line) }
        if let own = id as? String, own.hasPrefix(Self.ownIDPrefix) {
            return answered(String(own.dropFirst(Self.ownIDPrefix.count)), message, by: child)
        }
        let method = unanswered.removeValue(forKey: Self.key(id))?.method
        send(line)
        if let method, let result = message["result"] as? [String: Any] { record(method, result) }
        putAwayWhenQuiet()
    }

    /// The server's answer to a request of the proxy's own.
    private func answered(_ method: String, _ message: [String: Any], by child: any OnDemandChild) {
        guard let result = message["result"] as? [String: Any] else {
            let problem = "the server refused \(method): \(message["error"] ?? "no reason given")"
            guard method == "initialize" else { return log(problem) }
            generation += 1
            child.stop()
            return fail(problem, status: 1)
        }
        guard method == "initialize" else {
            let known = card?.lists[method]
            record(method, result)
            if let known, known as NSDictionary != result as NSDictionary, let change = Self.listChanges[method] {
                write(["jsonrpc": "2.0", "method": change])
            }
            return
        }
        state = .running(child)
        tell(child, ["jsonrpc": "2.0", "method": "notifications/initialized"])
        let held = waiting
        waiting = []
        for message in held { pass(message, to: child) }
        card?.hello = result
        // The card may be from before an update of the server.
        for method in (card?.lists.keys.sorted() ?? []) {
            tell(child, ["jsonrpc": "2.0", "id": Self.ownIDPrefix + method, "method": method])
        }
    }

    /// Keeps what the server says of itself.
    private func record(_ method: String, _ result: [String: Any]) {
        if method == "initialize" {
            guard let version = greeting["protocolVersion"] as? String else { return uncacheable = true }
            card = ServerCard(requestedVersion: version, hello: result, lists: [:])
            return
        }
        guard Self.listChanges[method] != nil else { return }
        if result["nextCursor"] != nil { uncacheable = true }
        guard !uncacheable, card != nil else { return }
        card?.lists[method] = result
        if let card { save(card) }
    }

    /// A server only its lists were asked of has nothing to lose: the card answers for it from here.
    private func putAwayWhenQuiet() {
        guard !used, !uncacheable, card?.lists.isEmpty == false else { return }
        activity += 1
        let mine = activity
        after(Self.quietPeriod) { [weak self] in
            guard let self, mine == activity, !used, !uncacheable, unanswered.isEmpty,
                  case .running(let child) = state else { return }
            generation += 1
            state = .away
            child.stop()
        }
    }

    private func serverEnded(_ status: Int32, generation: Int) {
        guard generation == self.generation else { return }
        fail("the server exited with status \(status)", status: status)
    }

    /// Answers every request still open with `reason` and ends the proxy.
    private func fail(_ reason: String, status: Int32) {
        log(reason)
        refuseOpenRequests(reason)
        finish(status)
    }

    private func refuseOpenRequests(_ reason: String) {
        let open = waiting.compactMap { $0["id"] } + unanswered.values.map(\.id)
        waiting = []
        unanswered = [:]
        for id in open {
            write(["jsonrpc": "2.0", "id": id, "error": ["code": -32000, "message": reason] as [String: Any]])
        }
    }

    // MARK: - Messages

    private func parse(_ line: Data, from who: String) -> [String: Any]? {
        do {
            if let message = try JSONSerialization.jsonObject(with: line) as? [String: Any] { return message }
            log("\(who) wrote a line that is not a JSON object")
        } catch {
            log("\(who) wrote a line that is not JSON — \(error.localizedDescription)")
        }
        return nil
    }

    private func tell(_ child: any OnDemandChild, _ message: [String: Any]) {
        do {
            try child.send(JSONSerialization.data(withJSONObject: message))
        } catch {
            // Its exit, reported on its own, answers what was asked.
            log("could not write to the server — \(error.localizedDescription)")
        }
    }

    private func write(_ message: [String: Any]) {
        do {
            send(try JSONSerialization.data(withJSONObject: message))
        } catch {
            log("could not write an answer — \(error.localizedDescription)")
        }
    }

    /// `hello` with the promise that changed lists are announced, which the proxy may have to do.
    private static func announcingChanges(_ hello: [String: Any]) -> [String: Any] {
        var hello = hello
        guard var capabilities = hello["capabilities"] as? [String: Any] else { return hello }
        for name in ["tools", "prompts", "resources"] {
            guard var capability = capabilities[name] as? [String: Any] else { continue }
            capability["listChanged"] = true
            capabilities[name] = capability
        }
        hello["capabilities"] = capabilities
        return hello
    }

    private static func isLaterPage(_ message: [String: Any]) -> Bool {
        (message["params"] as? [String: Any])?["cursor"] != nil
    }

    private static func key(_ id: Any) -> String {
        id is String ? "s:\(id)" : "n:\(id)"
    }
}
