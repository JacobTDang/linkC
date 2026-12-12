import Foundation

/// Where the REPL's lines come from. The real one reads a terminal (`DshTerminalInput`); a test feeds it.
public protocol DshInput: AnyObject {
    /// The next line the user submits, with the newlines of a paste kept in it; nil when the input ends.
    func readLine() -> String?
    /// A run starts: `onInterrupt` is to be called when the user presses Ctrl-C until `endRun`.
    func beginRun(onInterrupt: @escaping @Sendable () -> Void)
    func endRun()
}

/// The chat a linkC dsh terminal runs (`linkc dsh`). dsh has no terminal UI, so each message runs
/// `dsh --profile headless --patch <overlay> --json [--session-id <id>] -` once with the message on
/// standard input, prints the events as plain text (`DshRenderer`), and prints the prompt again. The
/// first run names no session; the id from its `session` event is kept for every later one. linkC reads
/// the screen by the markers in `DshMarkers`, and reads the session id from `Settings.sessionFile`.
///
/// The overlay (`DshOverlay`) is written to a private temporary file when the REPL starts and removed
/// when it ends. Nothing is written to `~/.dsh`, and the OpenRouter key is dsh's own: the REPL never
/// reads it.
public final class DshREPL: @unchecked Sendable {
    public struct Settings {
        /// The `dsh` to run.
        public var dshPath: String
        /// The folder every run starts in.
        public var directory: String
        /// The environment dsh runs in. `LINKC_SESSION`, when set, names this terminal's linkC session.
        public var environment: [String: String]
        /// linkC's tool server (`linkc-mcp`); nil runs dsh without it.
        public var mcpCommand: String?
        /// Where the overlay file is written.
        public var overlayDirectory: URL
        /// Where the dsh session's id is recorded for linkC; nil outside linkC.
        public var sessionFile: URL?

        public init(
            dshPath: String, directory: String, environment: [String: String], mcpCommand: String?,
            overlayDirectory: URL, sessionFile: URL?
        ) {
            self.dshPath = dshPath
            self.directory = directory
            self.environment = environment
            self.mcpCommand = mcpCommand
            self.overlayDirectory = overlayDirectory
            self.sessionFile = sessionFile
        }
    }

    private let options: DshCommand.Options
    private let settings: Settings
    private let input: DshInput
    private let output: (String) -> Void

    private let lock = NSLock()
    private var sessionId: String?
    private var live: Process?
    private var interrupted = false
    private var reportedUnsavedSession = false
    private var overlayFile: URL?
    private var closing = false

    /// How long the REPL waits, after dsh exits, for a process it started to let go of the output.
    private static let drainTimeout: TimeInterval = 2
    /// How long `cleanup` gives dsh to answer SIGTERM before it sends SIGKILL.
    public static let terminationGrace: TimeInterval = 2

    public init(options: DshCommand.Options, settings: Settings, input: DshInput, output: @escaping (String) -> Void) {
        self.options = options
        self.settings = settings
        self.input = input
        self.output = output
        self.sessionId = options.resume
    }

    /// Stops the run that is live, as Ctrl-C does: dsh gets SIGINT and the REPL goes on. Nothing happens
    /// when no run is live.
    public func interrupt() {
        lock.lock()
        defer { lock.unlock() }
        guard let process = live, process.isRunning else { return }
        interrupted = true
        process.interrupt()
    }

    /// Whether `cleanup` has been called: the chat is being closed from outside (SIGHUP, SIGTERM) and does
    /// not start another run or print anything more.
    public var isClosing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closing
    }

    /// Runs until the input ends. Returns the exit status: 0 at the end of the input, 1 when it could not start.
    public func run() -> Int32 {
        // A run that exits before reading its task must not kill the REPL when the task is written.
        signal(SIGPIPE, SIG_IGN)
        let model = (options.model ?? DshFreeModels.defaultModel).trimmingCharacters(in: .whitespacesAndNewlines)
        guard DshFreeModels.isFree(model) else {
            say(DshMarkers.error(code: "MODEL", message: "\(model) is not a free DeepSeek model"))
            return 1
        }
        let overlay: URL
        do {
            overlay = try writeOverlay(model: model)
        } catch {
            say(DshMarkers.error(code: "OVERLAY", message: "could not write dsh's overlay: \(error)"))
            return 1
        }
        lock.lock()
        overlayFile = overlay
        lock.unlock()
        defer { removeOverlay() }

        say("dsh · \(model) · Ctrl-D exits")
        if let resumed = options.resume {
            say(DshMarkers.session(resumed))
            record(sessionId: resumed)
        }
        if let prompt = options.prompt {
            say(DshMarkers.prompt + prompt)
            runOnce(prompt, overlay: overlay)
        }
        while !isClosing {
            emit(DshMarkers.prompt)
            guard let line = input.readLine() else {
                emit("\n")
                return 0
            }
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { runOnce(text, overlay: overlay) }
        }
        return 0
    }

    /// Closes the chat from outside, as a closed terminal (SIGHUP) or a SIGTERM must before the process exits:
    /// the run that is live gets SIGTERM and `grace` seconds to end, then SIGKILL; the overlay is removed.
    /// Returns once dsh is gone. From then on the chat starts no run and prints nothing. Safe to call twice,
    /// and while the chat itself is ending.
    public func cleanup(grace: TimeInterval = DshREPL.terminationGrace) {
        lock.lock()
        closing = true
        let process = live
        lock.unlock()
        if let process, process.isRunning {
            process.terminate()
            if !waitForExit(process, within: grace) {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                _ = waitForExit(process, within: Self.drainTimeout)
            }
        }
        removeOverlay()
    }

    private func waitForExit(_ process: Process, within seconds: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while process.isRunning {
            if Date() >= deadline { return false }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return true
    }

    private func removeOverlay() {
        lock.lock()
        let file = overlayFile
        overlayFile = nil
        lock.unlock()
        if let file { try? FileManager.default.removeItem(at: file) }
    }

    private func say(_ line: String) {
        emit(line + "\n")
    }

    /// Every write goes through here: a chat being closed writes no more, to a terminal that may be gone.
    private func emit(_ text: String) {
        guard !isClosing else { return }
        output(text)
    }

    // MARK: - The overlay

    private func writeOverlay(model: String) throws -> URL {
        var mcp: DshOverlay.MCPServer?
        if let command = settings.mcpCommand, let session = settings.environment["LINKC_SESSION"], !session.isEmpty {
            mcp = DshOverlay.MCPServer(
                command: command,
                environment: ["LINKC_SESSION": session, "LINKC_AGENT": AgentKind.dsh.rawValue])
        }
        let text = try DshOverlay.yaml(model: model, mcp: mcp)
        let fm = FileManager.default
        try fm.createDirectory(at: settings.overlayDirectory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let url = settings.overlayDirectory.appendingPathComponent("dsh-overlay-\(UUID().uuidString).yml")
        guard fm.createFile(atPath: url.path, contents: Data(text.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw LinkCError.process("\(url.path) could not be created")
        }
        return url
    }

    // MARK: - One run

    private func arguments(overlay: URL, session: String?) -> [String] {
        // --patch is a launcher flag: it comes before the app's own (--json, --session-id).
        var arguments = ["--profile", "headless", "--patch", overlay.path, "--json"]
        if let session { arguments += ["--session-id", session] }
        return arguments + ["-"]
    }

    private func runOnce(_ text: String, overlay: URL) {
        guard !isClosing else { return }
        say(DshMarkers.working)
        if let refusal = SelfLaunch.refusal(executable: settings.dshPath) {
            say(DshMarkers.error(code: "LAUNCH", message: "not running \(settings.dshPath): \(refusal)"))
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: settings.dshPath)
        let startedWith = currentSessionId()
        process.arguments = arguments(overlay: overlay, session: startedWith)
        process.currentDirectoryURL = URL(fileURLWithPath: settings.directory)
        process.environment = settings.environment
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            say(DshMarkers.error(code: "LAUNCH", message: "could not run \(settings.dshPath): \(error.localizedDescription)"))
            return
        }
        lock.lock()
        live = process
        interrupted = false
        let alreadyClosing = closing
        lock.unlock()
        // `cleanup` ran between the launch and here, so it did not see this run.
        if alreadyClosing { process.terminate() }
        input.beginRun { [weak self] in self?.interrupt() }

        let readers = DispatchGroup()
        let state = RunState(renderer: DshRenderer(knownSessionId: currentSessionId()))
        readers.enter()
        Thread.detachNewThread {
            defer { readers.leave() }
            self.pump(stdout.fileHandleForReading, state: state)
        }
        readers.enter()
        Thread.detachNewThread {
            defer { readers.leave() }
            let data = stderr.fileHandleForReading.readDataToEndOfFile()
            state.setStderr(String(decoding: data, as: UTF8.self))
        }
        Thread.detachNewThread {
            // A child that exited without reading its task makes this fail; its status says why.
            try? stdin.fileHandleForWriting.write(contentsOf: Data(text.utf8))
            try? stdin.fileHandleForWriting.close()
        }

        process.waitUntilExit()
        _ = readers.wait(timeout: .now() + Self.drainTimeout)
        input.endRun()
        lock.lock()
        live = nil
        let wasInterrupted = interrupted
        lock.unlock()
        guard !isClosing else { return }

        for line in finish(process, state: state, interrupted: wasInterrupted) { say(line) }
        if let startedWith, !wasInterrupted { dropSessionIfUnconfirmed(startedWith, process: process, state: state) }
    }

    /// A session id is kept only when dsh confirmed it: a run that was given `id` and failed before any `session`
    /// event, or failed with an error about an unknown session, did not continue it. The id is dropped, so the next
    /// message starts a new session, and the terminal says so. A run that Ctrl-C stopped proves nothing and keeps it.
    private func dropSessionIfUnconfirmed(_ id: String, process: Process, state: RunState) {
        let snapshot = state.snapshot()
        let failed = snapshot.failure != nil || process.terminationReason == .uncaughtSignal
            || process.terminationStatus != 0 || !snapshot.finished
        guard failed else { return }
        let message = snapshot.failure?.message ?? DshRenderer.failure(fromStderr: snapshot.stderr)?.message
            ?? DshRenderer.lastLine(ofStderr: snapshot.stderr) ?? ""
        guard !snapshot.sawSession || Self.isUnknownSession(message) else { return }

        lock.lock()
        sessionId = nil
        lock.unlock()
        say("dsh: session \(id) could not be continued; the next message starts a new session")
        guard let file = settings.sessionFile, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            try FileManager.default.removeItem(at: file)
        } catch {
            say("dsh: could not clear the saved session id for linkC — \(error.localizedDescription)")
        }
    }

    /// dsh's words for a session id it cannot use: `session "<id>" does not exist; omit --session-id ...`, or
    /// one recorded elsewhere, or one it cannot adopt.
    static func isUnknownSession(_ message: String) -> Bool {
        let text = message.lowercased()
        guard text.contains("session") else { return false }
        return ["does not exist", "not found", "unknown session", "no such session", "cannot be adopted", "was recorded in"]
            .contains { text.contains($0) }
    }

    /// What the run's end adds, beyond the events: that it was stopped, or the error that ended it when dsh
    /// reported none through an event: the last `dsh: <CODE>: <message>` line of its standard error, else
    /// that stream's last line, else the exit status.
    private func finish(_ process: Process, state: RunState, interrupted: Bool) -> [String] {
        if interrupted { return [DshMarkers.stopped] }
        let snapshot = state.snapshot()
        guard snapshot.failure == nil else { return [] }
        let status = process.terminationStatus
        if process.terminationReason == .uncaughtSignal {
            return [DshMarkers.error(code: "SIGNAL_\(status)", message: "dsh was killed by signal \(status)")]
        }
        if status != 0 {
            if let failure = DshRenderer.failure(fromStderr: snapshot.stderr) {
                return [DshMarkers.error(code: failure.code, message: failure.message)]
            }
            let message = DshRenderer.lastLine(ofStderr: snapshot.stderr) ?? "dsh exited with status \(status)"
            return [DshMarkers.error(code: "EXIT_\(status)", message: message)]
        }
        return snapshot.finished ? [] : [DshMarkers.error(code: "NO_RESULT", message: "dsh finished without a result")]
    }

    /// Reads dsh's standard output a line at a time, prints what each line renders to, and keeps the
    /// session id as soon as it is known.
    private func pump(_ handle: FileHandle, state: RunState) {
        var buffer = Data()
        func consume(_ line: Data) {
            let (lines, sessionId) = state.render(String(decoding: line, as: UTF8.self))
            for text in lines { say(text) }
            if let sessionId, sessionId != currentSessionId() {
                lock.lock()
                self.sessionId = sessionId
                lock.unlock()
                record(sessionId: sessionId)
            }
        }
        while true {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                consume(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[buffer.index(after: newline)...])
            }
        }
        if !buffer.isEmpty { consume(buffer) }
    }

    private func currentSessionId() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return sessionId
    }

    /// Writes the session's id where linkC reads it. A write that fails is said once, in the terminal.
    private func record(sessionId: String) {
        guard let file = settings.sessionFile else { return }
        do {
            try sessionId.write(to: file, atomically: true, encoding: .utf8)
        } catch {
            lock.lock()
            let first = !reportedUnsavedSession
            reportedUnsavedSession = true
            lock.unlock()
            if first { say("dsh: could not save the session id for linkC — \(error.localizedDescription)") }
        }
    }

    /// What one run's reader threads share with the REPL.
    private final class RunState: @unchecked Sendable {
        private let lock = NSLock()
        private var renderer: DshRenderer
        private var stderr = ""

        init(renderer: DshRenderer) { self.renderer = renderer }

        func render(_ line: String) -> (lines: [String], sessionId: String?) {
            lock.lock()
            defer { lock.unlock() }
            let lines = renderer.render(line: line)
            return (lines, renderer.sessionId)
        }

        func setStderr(_ text: String) {
            lock.lock()
            stderr = text
            lock.unlock()
        }

        func snapshot() -> (failure: DshFailure?, finished: Bool, sawSession: Bool, stderr: String) {
            lock.lock()
            defer { lock.unlock() }
            return (renderer.failure, renderer.finished, renderer.sawSession, stderr)
        }
    }
}
