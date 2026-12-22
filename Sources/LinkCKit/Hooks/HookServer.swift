import Foundation
import Network
import os

/// Local loopback HTTP server that receives Claude Code HTTP hooks.
/// Responds 200 immediately and never blocks a turn. The body is an empty JSON object, the
/// context `contextFor` gives for the event, or the yes `acceptsPermission` gives to a permission prompt.
///
/// Binds `127.0.0.1` ONLY (never `0.0.0.0`/`::`) via `NWParameters.requiredLocalEndpoint`.
/// Accepted connections are driven on a single dedicated serial queue. `start()`/`stop()`
/// and the `port` getter may be called from whatever thread owns this server, so the two
/// pieces of state they touch (`listener`, `_resolvedPort`) are guarded by `stateLock`.
public final class HookServer: @unchecked Sendable {
    private let requestedPort: UInt16
    private let maxRequestBytes: Int
    private let queue = DispatchQueue(label: "com.linkc.hookserver")
    private let stateLock = NSLock()
    private var _resolvedPort: UInt16
    private var listener: NWListener?
    /// Accepted connections still in flight, keyed by identity. Guarded by `stateLock` so
    /// `stop()` can cancel them all; entries are removed as each connection completes.
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var _onEvent: (@Sendable (HookEvent) -> Void)?

    /// Called on each decoded event. The caller is responsible for hopping to the main actor.
    /// Invoked on the server's internal queue — keep it fast; it runs before the response
    /// is sent, but the response path itself does no other work regardless. Guarded by
    /// `stateLock` (like `listener`/`_resolvedPort`) since it is set on the caller's thread
    /// and read on the dispatch queue.
    public var onEvent: (@Sendable (HookEvent) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onEvent }
        set { stateLock.lock(); _onEvent = newValue; stateLock.unlock() }
    }

    private var _contextFor: (@Sendable (HookEvent) -> String?)?

    /// What to tell the model in the answer to an event, or nil for nothing. Asked for every decoded
    /// event, before `onEvent`; the answer is sent only for an event with a `contextEvent`. The agent
    /// waits for it. Same queue, locking, and speed rules as `onEvent`.
    public var contextFor: (@Sendable (HookEvent) -> String?)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _contextFor }
        set { stateLock.lock(); _contextFor = newValue; stateLock.unlock() }
    }

    private var _acceptsPermission: (@Sendable (HookEvent) async -> Bool)?

    /// Whether to say yes to the permission prompt an event announces. Asked instead of `contextFor` and
    /// `onEvent`; without a yes the CLI asks the user as it always does. The agent waits for the answer.
    public var acceptsPermission: (@Sendable (HookEvent) async -> Bool)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _acceptsPermission }
        set { stateLock.lock(); _acceptsPermission = newValue; stateLock.unlock() }
    }

    private var _onStatusLine: (@Sendable (AgentUsage) -> Void)?

    /// The `X-LinkC-Event` value a status line posts with. Its body is Claude's status JSON, not
    /// a hook payload. New sessions no longer post: their status line writes a file that
    /// `StatusLineFeed` watches. This stays for a session still running the `curl` status line an
    /// earlier build gave it, which keeps that command until the session is relaunched.
    public static let statusLineEvent = "status_line"

    /// Called with Claude's rate limits each time a session's status line reports them. Same
    /// queue, locking, and speed rules as `onEvent`.
    public var onStatusLine: (@Sendable (AgentUsage) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onStatusLine }
        set { stateLock.lock(); _onStatusLine = newValue; stateLock.unlock() }
    }

    private var _requiredToken: String?

    /// Per-run shared secret. When set, a request must carry it in `X-LinkC-Token` or its
    /// event is DROPPED (the response is still 200 — never block a turn). The loopback port
    /// is reachable by every local process; the token is what makes events trustworthy.
    /// Guarded by `stateLock` like `onEvent`.
    public var requiredToken: String? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _requiredToken }
        set { stateLock.lock(); _requiredToken = newValue; stateLock.unlock() }
    }

    /// Where the newest Claude status-line body this process has seen is cached to disk, so
    /// `linkc-mcp` — a separate process per workspace, with no access to this server's
    /// in-memory `onStatusLine` callback — can read the same `rate_limits` figures the inspector
    /// shows instead of a structurally different (and much slower) transcript scan. The app passes
    /// `defaultStatusLineCacheURL()`; there is no default here, so a test cannot reach the real
    /// file by leaving the argument out. The coordinator reads it back at launch.
    let statusLineCacheURL: URL

    /// - Parameter maxRequestBytes: hard cap on the total header+body bytes buffered for a
    ///   single request. A connection that exceeds it (or declares a larger `Content-Length`)
    ///   is dropped, bounding memory against a buggy/hostile local client. The default leaves room
    ///   for an Edit or Write hook, which repeats the whole file it changed up to three times.
    public init(port: UInt16, maxRequestBytes: Int = 8 << 20, statusLineCacheURL: URL) {
        self.requestedPort = port
        self._resolvedPort = port
        self.maxRequestBytes = maxRequestBytes
        self.statusLineCacheURL = statusLineCacheURL
    }

    /// `~/Library/Application Support/linkC/claude-status-line.json` — matches the folder
    /// `AppCoordinator`'s production initializer already writes its own state under.
    public static func defaultStatusLineCacheURL() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("linkC/claude-status-line.json", isDirectory: false)
    }

    /// The bound port. Equal to the requested port, except when constructed with `0`
    /// (ephemeral), in which case this reflects the OS-assigned port once `start()` returns.
    public var port: UInt16 {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _resolvedPort
    }

    /// Binds and starts listening. Synchronous: by the time this returns, either the
    /// listener is `.ready` (and `.port` reflects the real bound port) or it has thrown.
    public func start() throws {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: Self.wirePort(requestedPort))

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            throw LinkCError.server("failed to create hook listener: \(error)")
        }

        newListener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        let semaphore = DispatchSemaphore(value: 0)
        // OSAllocatedUnfairLock (not NSLock + captured var): strict concurrency can verify
        // state protected *inside* the lock, so this stays data-race-free by construction.
        let outcomeBox = OSAllocatedUnfairLock<Result<Void, Error>?>(initialState: nil)

        newListener.stateUpdateHandler = { state in
            let resolved: Result<Void, Error>?
            switch state {
            case .ready: resolved = .success(())
            case .failed(let error), .waiting(let error): resolved = .failure(error)
            default: resolved = nil
            }
            guard let resolved else { return }
            let isFirst = outcomeBox.withLock { current -> Bool in
                guard current == nil else { return false }
                current = resolved
                return true
            }
            if isFirst { semaphore.signal() }
        }

        newListener.start(queue: queue)
        semaphore.wait()

        let resolvedOutcome = outcomeBox.withLock { $0 }

        switch resolvedOutcome {
        case .success:
            stateLock.lock()
            _resolvedPort = newListener.port?.rawValue ?? requestedPort
            listener = newListener
            stateLock.unlock()
        case .failure(let error):
            newListener.cancel()
            throw LinkCError.server("hook listener failed to start on 127.0.0.1:\(requestedPort): \(error)")
        case nil:
            newListener.cancel()
            throw LinkCError.server("hook listener did not report a state before start() returned")
        }
    }

    /// Cancels the listener and every in-flight connection. Idempotent; safe to call even
    /// if `start()` was never called or already failed.
    public func stop() {
        stateLock.lock()
        let current = listener
        listener = nil
        let liveConnections = Array(connections.values)
        connections.removeAll()
        stateLock.unlock()
        current?.cancel()
        for connection in liveConnections {
            connection.cancel()
        }
    }

    // MARK: - Connection handling

    private func track(_ connection: NWConnection) {
        stateLock.lock()
        connections[ObjectIdentifier(connection)] = connection
        stateLock.unlock()
    }

    private func untrack(_ connection: NWConnection) {
        stateLock.lock()
        connections.removeValue(forKey: ObjectIdentifier(connection))
        stateLock.unlock()
    }

    private func accept(_ connection: NWConnection) {
        track(connection)
        connection.start(queue: queue)
        receive(on: connection, buffered: Data())
    }

    private func receive(on connection: NWConnection, buffered: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else {
                // Server deallocated mid-receive — don't leak the fd.
                connection.cancel()
                return
            }

            var buffer = buffered
            if let data, !data.isEmpty {
                buffer.append(data)
            }

            switch Self.parseRequest(buffer, maxBytes: self.maxRequestBytes) {
            case .complete(let request):
                self.respond(on: connection, request: request)
                return
            case .tooLarge:
                // Bounded: reject an oversized request rather than buffering it. Never
                // sends a response. A tool call on a very large file can get here too, and its
                // event is lost, so it is logged.
                LogOnce.shared.say("a hook request over \(self.maxRequestBytes) bytes was dropped unread")
                self.untrack(connection)
                connection.cancel()
                return
            case .incomplete:
                break
            }

            guard error == nil, !isComplete else {
                self.untrack(connection)
                connection.cancel()
                return
            }

            self.receive(on: connection, buffered: buffer)
        }
    }

    /// Decode (if recognized) then ALWAYS respond 200 immediately, with `{}`, the context
    /// `contextFor` gives or a yes to a permission prompt — no other work on this path. Never withholds
    /// or delays the response for an unrecognized event, and never returns anything but success: this
    /// must never be able to deny a Claude tool.
    private func respond(on connection: NWConnection, request: ParsedRequest) {
        var answer = Data("{}".utf8)
        if tokenMatches(request.headers) {
            if Self.header("X-LinkC-Event", in: request.headers) == Self.statusLineEvent {
                deliverStatusLine(request.body)
            } else if let event = HookEventDecoder.decode(headers: request.headers, body: request.body) {
                if event.kind == .permissionRequest {
                    guard let acceptsPermission else { return send(answer, on: connection) }
                    Task { [weak self] in
                        let accepted = await acceptsPermission(event)
                        self?.send(accepted ? Self.acceptance : Data("{}".utf8), on: connection)
                    }
                    return
                }
                if let context = contextFor?(event), let name = event.contextEvent {
                    answer = Self.answer(context, to: name)
                }
                onEvent?(event) // synchronized read (see `onEvent`)
            }
        }
        send(answer, on: connection)
    }

    /// The hook output that accepts the permission prompt it answers.
    private static let acceptance = Data(
        #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#.utf8)

    private func send(_ answer: Data, on connection: NWConnection) {
        // The connection is closed right after this response, so say so: without it an HTTP/1.1
        // client keeps the socket for its next request and finds it gone.
        let head = "HTTP/1.1 200 OK\r\nContent-Length: \(answer.count)\r\nConnection: close\r\n\r\n"
        let response = Data(head.utf8) + answer
        connection.send(content: response, completion: .contentProcessed { [weak self] _ in
            self?.untrack(connection)
            connection.cancel()
        })
    }

    /// The hook output that adds `context` for the model, or an empty one, logged, when it cannot be encoded.
    private static func answer(_ context: String, to event: HookContextEvent) -> Data {
        do {
            return try JSONEncoder().encode(
                ["hookSpecificOutput": ["hookEventName": event.rawValue, "additionalContext": context]])
        } catch {
            NSLog("[linkC] a hook answer could not be encoded — %@", String(describing: error))
            return Data("{}".utf8)
        }
    }

    /// A body with no windows is normal (an API-key plan, or before a session's first reply) and
    /// delivers nothing. One that is not Claude's status JSON is logged: a renamed field must not
    /// read as "no reading yet" forever without a trace.
    private func deliverStatusLine(_ body: Data) {
        do {
            if let reading = try ClaudeRateLimits.decode(body, receivedAt: Date()) {
                acceptStatusLine(body: body, reading: reading)
            }
        } catch {
            NSLog("[linkC] a status line report could not be read — %@", String(describing: error))
        }
    }

    /// Takes a status report already decoded to `reading`, whichever way it arrived: hands the
    /// reading to `onStatusLine` and caches the raw body for `linkc-mcp`. Same speed rules as
    /// `onStatusLine`; callable from any queue.
    public func acceptStatusLine(body: Data, reading: AgentUsage) {
        onStatusLine?(reading)
        cacheStatusLineBody(body)
    }

    /// Persists the raw body so `ClaudeRateLimits.cachedReading(at:)` can decode the same
    /// reading later from another process, using the file's own mtime as `receivedAt` — never
    /// blocks the hook response on this, and a write failure is logged, not thrown: the
    /// in-process `onStatusLine` callback already fired regardless.
    private func cacheStatusLineBody(_ body: Data) {
        let url = statusLineCacheURL
        let parent = url.deletingLastPathComponent()
        do {
            if !FileManager.default.fileExists(atPath: parent.path) {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            }
            try body.write(to: url, options: .atomic)
        } catch {
            NSLog("[linkC] could not cache the status line reading at %@ — %@", url.path, String(describing: error))
        }
    }

    /// True when no token is required, or the request's `X-LinkC-Token` equals the required one.
    private func tokenMatches(_ headers: [String: String]) -> Bool {
        guard let required = requiredToken else { return true }
        return Self.header("X-LinkC-Token", in: headers) == required
    }

    /// Case-insensitive header lookup, matching the decoder's convention.
    private static func header(_ name: String, in headers: [String: String]) -> String? {
        headers.first { $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    // MARK: - Minimal HTTP/1.1 request parsing

    private struct ParsedRequest {
        let headers: [String: String]
        let body: Data
    }

    private enum ParseResult {
        case complete(ParsedRequest)
        case incomplete   // more bytes needed
        case tooLarge     // exceeds `maxBytes` — drop the connection
    }

    /// `.incomplete` when more bytes are needed (incomplete headers, or body shorter than
    /// `Content-Length`); `.tooLarge` when the buffered bytes or a declared `Content-Length`
    /// exceed `maxBytes`. Never throws — a merely unparsable request simply never completes,
    /// and the connection is dropped once the client stops sending / closes.
    private static func parseRequest(_ buffer: Data, maxBytes: Int) -> ParseResult {
        if buffer.count > maxBytes { return .tooLarge }

        let headerTerminator = Data("\r\n\r\n".utf8)
        guard let terminatorRange = buffer.range(of: headerTerminator) else { return .incomplete }
        guard let headBlock = String(data: buffer[..<terminatorRange.lowerBound], encoding: .utf8) else { return .incomplete }

        // First line is the request line ("POST /hook HTTP/1.1") — the server treats
        // every path/method alike, so only the headers are extracted from it.
        var lines = headBlock.components(separatedBy: "\r\n")
        guard !lines.isEmpty else { return .incomplete }
        lines.removeFirst()

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = String(line[line.startIndex..<colon]).trimmingCharacters(in: .whitespaces)
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            headers[key] = value
        }

        let contentLength = headers.first { $0.key.caseInsensitiveCompare("Content-Length") == .orderedSame }
            .flatMap { Int($0.value) } ?? 0
        // Reject a declared body larger than the cap up front, before waiting to buffer it.
        if contentLength > maxBytes { return .tooLarge }

        let bodyStart = terminatorRange.upperBound
        guard buffer.distance(from: bodyStart, to: buffer.endIndex) >= contentLength else { return .incomplete }
        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        return .complete(ParsedRequest(headers: headers, body: Data(buffer[bodyStart..<bodyEnd])))
    }

    /// `NWEndpoint.Port(rawValue: 0)` isn't a real bindable port — `.any` is the correct
    /// spelling for "let the OS assign an ephemeral one" (which `init(port: 0)` requests).
    private static func wirePort(_ raw: UInt16) -> NWEndpoint.Port {
        raw == 0 ? .any : (NWEndpoint.Port(rawValue: raw) ?? .any)
    }
}
