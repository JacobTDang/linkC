import AppKit
import Foundation
import ObjectiveC
import SwiftTerm
import os

/// One embedded terminal running a `claude` process for a linkC session.
///
/// Wraps a SwiftTerm `LocalProcessTerminalView` — an AppKit NSView hosting a real PTY. The
/// view is created lazily so a session that is made but never shown/started never spins up a
/// view or a process. All access is on the main actor.
@MainActor
public final class TerminalSession {
    /// linkC's own session id — the correlation key shared with the store and hook events.
    public let id: String
    public let cwd: String
    public let title: String
    public let initialAgentKind: AgentKind
    public private(set) var agentKind: AgentKind

    /// Fired on the main actor when the child process exits — for ANY reason, including being
    /// killed by `terminate()`. Carries the exit code (nil when the exit was an IO error).
    public var onTerminated: ((Int32?) -> Void)?
    /// Fired on the main actor when the user types or pastes into the terminal. Not for what linkC
    /// injects with `sendInput`, nor for the terminal's own replies to the program in it, nor
    /// for the arrow keys the scroll wheel becomes over a full-screen program.
    public var onUserInput: (() -> Void)?
    /// Separate from the client's exit callback so the manager can keep this object — and
    /// SwiftTerm's waitpid monitor — alive until the exit has actually been observed.
    var onProcessReaped: (() -> Void)?

    /// Held strongly: `LocalProcessTerminalView.processDelegate` is a `weak` reference.
    private let processDelegate = ProcessDelegate()

    /// Backing store for the lazily-created view. Kept as an optional (rather than a `lazy
    /// var`) so `terminate()` can ask "was a process ever started?" without forcing the view
    /// — and a live PTY — into existence.
    private var _terminalView: LinkCTerminalView?

    /// Child liveness, flipped to false SYNCHRONOUSLY inside SwiftTerm's exit delegate — on
    /// whichever thread it fires, in the same call chain that reaps the pid — so a signal can
    /// never target a pid that was reaped a runloop ago and recycled by the OS. (A microscopic
    /// window between SwiftTerm's waitpid and this flip is unavoidable without owning the reap;
    /// it is instructions wide, not runloop wide.) A lock, not a main-actor var: the exit
    /// delegate may arrive off-main, and reading SwiftTerm's own `process.running` races its IO
    /// queue (TSan-confirmed).
    private let liveness = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// Set once at spawn on the main actor; never reused across restarts (sessions start once).
    private var childPid: pid_t = -1
    /// The spawned shell's pid (`-1` before spawn). Used by the app to heartbeat presence.
    public var processId: pid_t { childPid }
    /// True while the child process is alive, reading the same lock `sendInput` and
    /// `terminate()` guard on. The relay checks this immediately before recording a message as
    /// delivered — durably marking delivery for a child that is already gone would lose the
    /// message silently, and `sendInput` logs any residual race with child exit.
    public var isRunning: Bool { liveness.withLock { $0 } }
    /// Idempotence for `terminate()` (main-actor only).
    private var terminationRequested = false

    public init(id: String, cwd: String, title: String, agentKind: AgentKind = .shell) {
        self.id = id
        self.cwd = cwd
        self.title = title
        self.initialAgentKind = agentKind
        self.agentKind = agentKind
    }

    /// Whether this terminal was launched as Claude. Its state and kind come from hook events for
    /// good: nothing running inside it changes them, so its process tree is never worth walking.
    public var isHookDriven: Bool { initialAgentKind == .claude }

    /// The agent running in this terminal's child process tree, or the kind the session started
    /// as when there is none. The tree is only walked again when the terminal's foreground
    /// process group moved or the last walk is over `ForegroundAgentSampler.reprobeInterval` old;
    /// `fresh` walks it regardless, for a caller that is about to persist the answer.
    @discardableResult
    public func sampleForegroundAgent(fresh: Bool = false) -> AgentKind {
        guard childPid > 0 else { return agentKind }
        if fresh { foregroundAgent.forget() }
        let probe = agentProbe
        let pid = childPid
        let detected = foregroundAgent.sample(
            foreground: foregroundGroup(),
            now: probe.now(),
            probe: { probe.inTree(pid) }
        )
        let live = detected ?? initialAgentKind
        // A Grok worker runs Cursor's CLI, so its process reads as Cursor; it is still Grok.
        agentKind = (initialAgentKind == .grok && live == .cursor) ? .grok : live
        return agentKind
    }

    /// Whether the agent CLI is actually running in this terminal — it is the terminal's own
    /// process or runs beneath it. Walks the tree every call, so the caller keeps it to the moments
    /// that need a definite answer (a session still booting).
    public func agentProcessIsRunning() -> Bool {
        agentProbe.atOrUnder(childPid) != nil
    }

    /// Whether an agent of `kind` running beneath this terminal's shell is its foreground job: what is typed goes to
    /// the agent and not to the shell. False for an agent stopped with Ctrl-Z or sent to the background.
    func agentHoldsTerminal(kind: AgentKind) -> Bool {
        childPid > 0 && agentProbe.agentHoldsTerminal(childPid, kind)
    }

    /// The system probes agent detection uses; a test substitutes counting fakes.
    var agentProbe = AgentProbe.live
    private var foregroundAgent = ForegroundAgentSampler()
    /// Where the session reports a failure it carries on through; a test collects the lines.
    var log: (String) -> Void = { NSLog("%@", $0) }
    private var unreadableForegroundReads = 0
    /// The reads in a row that have to fail before it is worth a log line: a terminal that was
    /// only just spawned answers nothing until its child has a controlling tty.
    static let unreadableForegroundReadsBeforeLog = 3

    /// The terminal's foreground process group, nil when it cannot be read.
    private func foregroundGroup() -> pid_t? {
        guard isRunning else { return nil }
        if let group = agentProbe.foregroundGroup(childPid) {
            unreadableForegroundReads = 0
            return group
        }
        unreadableForegroundReads += 1
        if unreadableForegroundReads == Self.unreadableForegroundReadsBeforeLog {
            log("linkC: session \(id) could not read its terminal's foreground process group \(unreadableForegroundReads) times in a row; agent detection re-checks on a timer until it can")
        }
        return nil
    }

    /// Checks if this terminal's process has any running child processes (e.g. running bash commands, tests, compilers).
    public func hasActiveChildProcesses() -> Bool {
        guard childPid > 0 else { return false }
        return ProcessSnooper.hasChildProcesses(of: childPid)
    }

    /// The AppKit view to embed. Created on first access; retains the process delegate and
    /// marshals its callbacks (delivered on SwiftTerm's private queue) onto the main actor.
    public var terminalView: LinkCTerminalView {
        if let existing = _terminalView { return existing }
        let view = LinkCTerminalView(frame: NSRect(x: 0, y: 0, width: 760, height: 460))
        view.processDelegate = processDelegate
        view.onUserInput = { [weak self] in self?.onUserInput?() }
        view.nativeBackgroundColor = NSColor(calibratedWhite: 0.09, alpha: 1)
        view.nativeForegroundColor = NSColor(calibratedWhite: 0.92, alpha: 1)

        processDelegate.onExit = { [weak self, liveness] code in
            // Flip liveness in the SAME synchronous call chain as SwiftTerm's reap (see the
            // property doc) — the main-queue hop below is only for the cleanup callback.
            liveness.withLock { $0 = false }
            DispatchQueue.main.async { self?.handleTerminated(code) }
        }

        _terminalView = view
        return view
    }

    /// The inherited environment minus Claude Code's own session markers and Grok's terminal/Cursor
    /// markers. linkC may itself be running inside
    /// a claude session (launched from a terminal there, or via `open`, which forwards the caller's
    /// environment) — passing CLAUDECODE/CLAUDE_CODE_* through would make every spawned claude
    /// treat itself as a child session: transcript saving off, nested-session warnings. A Grok
    /// terminal's mark and Cursor folder go too, or every Cursor session would run as Grok; a Cursor
    /// folder the user chose is kept.
    static func scrubbedEnvironment(_ base: [String: String]) -> [String: String] {
        base.filter { key, value in
            key != "CLAUDECODE" && !key.hasPrefix("CLAUDE_CODE_")
                && key != AgentKind.workerEnvironmentKey
                && !(key == "CURSOR_CONFIG_DIR"
                     && URL(fileURLWithPath: value).lastPathComponent == AgentDescriptor.grokConfigFolderName)
        }
    }

    /// What a session's process starts with: the inherited environment scrubbed of Claude Code
    /// session markers, then the terminal's own capabilities, then the session's `overlay`
    /// (which wins), with `TERM=xterm-256color` forced and Homebrew guaranteed on `PATH` (a
    /// Finder-launched GUI app otherwise inherits a minimal PATH that lacks node and claude's
    /// other dependencies). SwiftTerm speaks the kitty graphics protocol, but Claude Code only
    /// draws pictures in a terminal that names itself kitty, Ghostty or iTerm2, so it is told.
    static func sessionEnvironment(inherited: [String: String], overlay: [String: String]) -> [String: String] {
        var environment = scrubbedEnvironment(inherited)
        environment["CLAUDE_CODE_FORCE_TERMINAL_IMAGES"] = "1"
        for (key, value) in overlay { environment[key] = value }
        environment["TERM"] = "xterm-256color"
        environment["PATH"] = pathEnsuringHomebrew(environment["PATH"])
        return environment
    }

    /// Launch `executable` in the PTY with `sessionEnvironment` (`env` overlaid).
    /// `execName` overrides argv[0] — dev terminals pass "-zsh"-style names so the shell runs
    /// as a login shell.
    public func start(executable: String, args: [String], env: [String: String], execName: String? = nil) throws {
        try Self.checkCanStart(executable: executable, cwd: cwd)
        let environment = Self.sessionEnvironment(inherited: ProcessInfo.processInfo.environment, overlay: env)
        let environmentArray = environment.map { "\($0.key)=\($0.value)" }
        terminalView.startProcess(
            executable: executable,
            args: args,
            environment: environmentArray,
            execName: execName,
            currentDirectory: cwd
        )
        // Capture once, on the spawning thread, before any concurrent activity — the only
        // data-race-free moment to read these from SwiftTerm.
        childPid = terminalView.process.shellPid
        // Fail loud on a spawn that never happened (missing/non-executable binary, fork
        // failure): SwiftTerm leaves shellPid at 0 and would otherwise report nothing useful.
        guard childPid > 0 else {
            throw LinkCError.process("failed to start \(executable) in \(cwd) — the process never spawned")
        }
        liveness.withLock { $0 = true }
    }

    /// Fail loud BEFORE forking: SwiftTerm forks even for a nonexistent executable (the exec
    /// failure happens asynchronously inside the child), which would manufacture a session
    /// that dies instantly with no surfaced error. Validate the deterministic
    /// preconditions here instead.
    static func checkCanStart(executable: String, cwd: String) throws {
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw LinkCError.process("cannot start session: \(executable) is missing or not executable")
        }
        // Never linkC itself, whichever agent's path led to it: it would restore every session again.
        if let refusal = SelfLaunch.refusal(executable: executable, ownExecutable: Bundle.main.executablePath) {
            throw LinkCError.process("cannot start session: \(refusal)")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: cwd, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw LinkCError.process("cannot start session: folder \(cwd) no longer exists")
        }
    }

    /// Kill the child process. A no-op if it was never started or has already exited. Fails
    /// loud (logs the errno) only when signalling a still-living child genuinely fails.
    public func terminate() {
        guard _terminalView != nil, childPid > 0, !terminationRequested else { return }
        guard liveness.withLock({ $0 }) else { return } // already exited and reaped
        terminationRequested = true
        // Signal the child directly instead of calling SwiftTerm's `view.terminate()`: that
        // method races its own childStopped handler on the IO queue (TSan-confirmed upstream
        // bug). A plain signal lets the exit flow through SwiftTerm's normal process monitor —
        // the same clean path as a natural exit — which also fires our onTerminated.
        kill(childPid, SIGTERM)
        // Give SIGTERM a real grace window (claude flushes and tears down MCP children), then
        // escalate to SIGKILL — but ONLY if the child hasn't exited-and-been-reaped meanwhile
        // (the liveness gate is what makes signalling here safe against pid recycling).
        // Capture the lock, pid, and id DIRECTLY — not via self: stopSession drops this
        // session's last strong reference right after terminate(), and a weak-self escalation
        // would die with it, leaving a SIGTERM-ignoring child alive as an invisible orphan.
        let pid = childPid
        let sessionId = id
        Task { [liveness] in
            try? await Task.sleep(for: .milliseconds(400))
            guard liveness.withLock({ $0 }) else { return }
            if kill(pid, SIGKILL) != 0, errno != ESRCH {
                NSLog("linkC: failed to kill terminal child pid %d for session %@: %s", pid, sessionId, strerror(errno))
            }
        }
    }

    /// The instant `acceptsPaste` was first observed to be true. Recorded lazily on first true
    /// read (main-actor only, like everything else here) — monotonic, and cleared only by
    /// `restartPasteSettle`, never by the child exiting. `dispatchTasks` reads this, not the flag alone,
    /// to require a settle margin before treating a session as a delivery candidate: the flag
    /// negotiates well before the CLI can actually consume input (see `AppCoordinator.
    /// defaultDeliverySettle` for the measurement).
    public private(set) var pasteReadySince: Date?

    /// Counts the settle margin again from the next read that finds paste on. For a terminal an agent was
    /// started in: the shell had paste on long before, and says nothing about whether the agent is ready.
    func restartPasteSettle() {
        pasteReadySince = nil
    }

    /// True once the child has turned on bracketed paste — the first moment a multi-line frame
    /// can be delivered as one unit rather than as a run of submitted lines.
    public var acceptsPaste: Bool {
        guard liveness.withLock({ $0 }) else { return false }
        let ready = _terminalView?.getTerminal().bracketedPasteMode ?? false
        if ready && pasteReadySince == nil {
            pasteReadySince = Date()
        }
        return ready
    }

    /// Settle before submitting text to a TUI, whether typed or bracketed-pasted.
    /// Claude Code 2.1.281 absorbs immediate and 75 ms Returns; 300 ms submits reliably.
    /// Raw multi-line shell input is submitted line by line without this TUI delay.
    static let pasteSettleMilliseconds = 300

    enum InputStep: Equatable {
        case text(String), pasteStart, pasteEnd, wait(milliseconds: Int), submit, keys(String)
    }

    static func inputPlan(for text: String, negotiatedPaste: Bool) -> [InputStep] {
        var trimmed = text
        while trimmed.hasSuffix("\n") || trimmed.hasSuffix("\r") || trimmed.hasSuffix("\r\n") {
            trimmed.removeLast()
        }
        guard !trimmed.isEmpty else { return [.submit] }
        if trimmed.contains("\n") {
            guard negotiatedPaste else { return [.text(trimmed), .submit] }
            return [.pasteStart, .text(trimmed), .pasteEnd,
                    .wait(milliseconds: pasteSettleMilliseconds), .submit]
        }
        return [.text(trimmed), .wait(milliseconds: pasteSettleMilliseconds), .submit]
    }

    /// Puts `text` into the prompt and leaves it there: pasted when the child has negotiated bracketed paste, typed
    /// as is when it has not, with no settle wait and no Return after it. Line breaks become spaces: a Return in
    /// the text would submit it, and speech has none to keep. Nothing for no text.
    static func pastePlan(for text: String, negotiatedPaste: Bool) -> [InputStep] {
        let line = text.components(separatedBy: .newlines).joined(separator: " ")
        guard !line.isEmpty else { return [] }
        return negotiatedPaste ? [.pasteStart, .text(line), .pasteEnd] : [.text(line)]
    }

    /// Where `keyPlan` pauses between two keys.
    static let keyGapMilliseconds = 50

    /// Each key on its own, with a gap before the next: no settle and no Return, since a key answers a
    /// dialog and a Return after it would land on whatever the dialog shows next.
    static func keyPlan(for keys: [String]) -> [InputStep] {
        keys.enumerated().flatMap { index, key -> [InputStep] in
            index == 0 ? [.keys(key)] : [.wait(milliseconds: keyGapMilliseconds), .keys(key)]
        }
    }

    private static let bracketedPasteStart: [UInt8] = [0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e]
    private static let bracketedPasteEnd: [UInt8] = [0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e]

    /// The most recently queued plan's task. A new `sendInput` chains onto it rather than
    /// replacing it outright, so plans for this session always run one after another in call
    /// order — the next plan's task awaits this one's completion (its submit included) before it
    /// writes anything of its own. Without this, a second `sendInput` arriving during the first
    /// plan's settle wait would write its text into the middle of the first delivery and both
    /// would submit. Only `sendInput` ever assigns this; no caller runs a plan directly.
    private var runningPlan: Task<Void, Never>?

    /// Sends text input to the running child process via the terminal PTY and submits it.
    /// Logs dropped input if the child process is not alive. Queued behind whatever this session
    /// is already sending — see `runningPlan` — so two calls can never interleave.
    ///
    /// Returns whether the child was alive and the plan was actually queued to it — `false` when
    /// the child had already exited by the time this call ran. A caller that marks delivery
    /// state on the strength of a send must check this rather than treat the call as
    /// fire-and-forget: it is the only synchronous signal that the residual liveness window (see
    /// `liveness`'s doc) landed on the wrong side.
    @discardableResult
    public func sendInput(_ text: String) -> Bool {
        guard liveness.withLock({ $0 }) else {
            // The residual window between a liveness check upstream and this call can never be
            // closed completely (see `liveness`'s doc). Log rather than drop silently, so a
            // message a caller believes was delivered — or thinks it sent — leaves a trace here
            // when it wasn't shown.
            NSLog("linkC: session %@ dropped input — child process is not running", id)
            return false
        }
        let plan = Self.inputPlan(for: text, negotiatedPaste: terminalView.getTerminal().bracketedPasteMode)
        if case .text(let raw) = plan.first, raw.contains("\n") {
            NSLog("linkC: session %@ has not negotiated bracketed paste; sending raw multi-line text", id)
        }
        queue(plan)
        return true
    }

    /// Puts `text` into the child's prompt without submitting it — see `pastePlan`. Queued behind whatever this
    /// session is already sending, like `sendInput`. Returns whether the child was alive and the text was queued
    /// to it; a caller that cannot say where the text went must surface that, not drop it.
    @discardableResult
    public func insertText(_ text: String) -> Bool {
        guard liveness.withLock({ $0 }) else {
            NSLog("linkC: session %@ dropped pasted text — child process is not running", id)
            return false
        }
        queue(Self.pastePlan(for: text, negotiatedPaste: terminalView.getTerminal().bracketedPasteMode))
        return true
    }

    private func queue(_ plan: [InputStep]) {
        let previous = runningPlan
        runningPlan = Task { @MainActor in
            await previous?.value
            await self.executeInputPlan(plan)
        }
    }

    /// Presses `keys` in the child, one after another, with no Return added: an answer to a dialog, not a
    /// message. Queued behind whatever this session is already sending, like `sendInput`. Returns whether
    /// the child was alive and the keys were queued to it.
    @discardableResult
    public func sendKeys(_ keys: [String]) -> Bool {
        guard liveness.withLock({ $0 }) else {
            NSLog("linkC: session %@ dropped keys — child process is not running", id)
            return false
        }
        queue(Self.keyPlan(for: keys))
        return true
    }

    /// Runs `steps` in order. A `.wait` suspends via `Task.sleep` before the plan continues;
    /// every other step re-checks liveness (`sendInputStep`) immediately before writing, and a
    /// dead child stops the plan right there with a log line. Only ever awaited from the chained
    /// task `sendInput` creates — never called directly — so one plan finishes, submit included,
    /// before the next one (this session's or any other caller's) writes a byte.
    private func executeInputPlan(_ steps: [InputStep]) async {
        for step in steps {
            if case .wait(let milliseconds) = step {
                do {
                    try await Task.sleep(for: .milliseconds(milliseconds))
                } catch {
                    NSLog("linkC: session %@ dropped pending input — settle interrupted: %@", id, String(describing: error))
                    return
                }
                continue
            }
            guard sendInputStep(step) else { return }
        }
    }

    private func sendInputStep(_ step: InputStep) -> Bool {
        guard liveness.withLock({ $0 }) else {
            NSLog("linkC: session %@ dropped input — child process is not running", id)
            return false
        }
        let view = terminalView
        view.sendingOwnInput {
            switch step {
            case .text(let text): view.send(txt: text)
            case .pasteStart: view.send(data: Self.bracketedPasteStart[...])
            case .pasteEnd: view.send(data: Self.bracketedPasteEnd[...])
            case .submit: view.send(txt: "\r")
            case .keys(let sequence): view.send(txt: sequence)
            case .wait: preconditionFailure("wait must be executed asynchronously")
            }
        }
        return true
    }

    /// The visible screen, read once. Reads the private backing store (not `terminalView`) so a
    /// never-shown session is never forced to spawn a view. Take one snapshot and pass it around
    /// rather than calling the row-level readers below one after another: each of those reads the
    /// whole buffer again.
    public func screenSnapshot() -> ScreenSnapshot {
        guard let view = _terminalView else { return .none }
        screenReadCount += 1
        let terminal = view.getTerminal()
        var rows: [String] = []
        for row in 0..<terminal.rows {
            if let line = terminal.getLine(row: row)?.translateToString(trimRight: true),
               !line.trimmingCharacters(in: .whitespaces).isEmpty {
                rows.append(line)
            }
        }
        return ScreenSnapshot(rows: rows)
    }

    /// The rows of `screenSnapshot()`, one for one, with every character drawn dim blanked and every empty cell a
    /// space: the example an empty prompt box shows is not text anyone typed. The CLI draws a draft, a pasted chip
    /// and the caret plain (the caret is the terminal's own cursor), so only dim is left out. Each character is read
    /// through the terminal, which keeps the ones outside the basic plane and the clusters the snapshot shows as
    /// blanks. Not a snapshot, and
    /// not counted as a screen read: it is for the one check that has to tell a draft from the example.
    public func plainRows() -> [String] {
        guard let view = _terminalView else { return [] }
        let terminal = view.getTerminal()
        var rows: [String] = []
        for row in 0..<terminal.rows {
            guard let line = terminal.getLine(row: row),
                  !line.translateToString(trimRight: true).trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            rows.append(line.translateToString(trimRight: true) { cell in
                let character = terminal.getCharacter(for: cell)
                return character == "\0" || cell.attribute.style.contains(.dim) ? " " : character
            })
        }
        return rows
    }

    /// Whether the program draws a screen of its own and scrolls it by the mouse, as Claude Code does in its
    /// full-screen mode.
    var isFullScreen: Bool {
        guard let terminal = _terminalView?.getTerminal() else { return false }
        return terminal.isCurrentBufferAlternate && terminal.mouseMode != .off
    }

    /// The user's messages on the screen. Without `whole` only the rows that start one, and those under them, are read,
    /// which costs next to nothing: it is asked for as the agent draws.
    func promptScreen(whole: Bool) -> (screen: PromptScreen, columns: Int) {
        guard let terminal = _terminalView?.getTerminal() else { return (PromptScreen(rows: []), 0) }
        let width = PromptScreen.conversationWidth(rows: terminal.rows, columns: terminal.cols) { row, column in
            guard let line = terminal.getLine(row: row), column < line.count else { return " " }
            return terminal.getCharacter(for: line[column])
        }
        var wasPrompt = false
        let rows = (0..<terminal.rows).map { row -> String in
            guard let line = terminal.getLine(row: row), line.count > 0 else { return "" }
            let first = terminal.getCharacter(for: line[0])
            defer { wasPrompt = first == "❯" }
            guard whole || wasPrompt || first == "❯" || first == "─" else { return "" }
            return line.translateToString(trimRight: true, startCol: 0, endCol: min(width, line.count)) { terminal.getCharacter(for: $0) }
        }
        return (PromptScreen(rows: rows), width)
    }

    /// Scrolls the program's own screen, in the mouse reports it asked for.
    func scroll(_ move: PromptJump.Move) {
        guard let view = _terminalView else { return }
        let bytes = switch move {
        // Over the conversation: near the bottom a list of choices would take the wheel.
        case .wheel(let events): String(repeating: "\u{1b}[<\(events < 0 ? 64 : 65);3;4M", count: abs(events))
        // Not where the last click was: two in the same place are a double-click, which selects a word.
        case .header: "\u{1b}[<0;\(headerClickColumn);1M\u{1b}[<0;\(headerClickColumn);1m"
        case .start: "\u{1b}[1;5H"
        case .end: "\u{1b}[1;5F"
        }
        if move == .header { headerClickColumn = headerClickColumn >= 24 ? 3 : headerClickColumn + 7 }
        view.sendingOwnInput { view.send(txt: bytes) }
    }

    private var headerClickColumn = 3

    /// How many times the buffer has been turned into rows — what a test asserts a sweep keeps to
    /// one per session.
    private(set) var screenReadCount = 0

    /// The last `lines` content rows of the terminal's visible screen, as plain text — for the
    /// Terminals screen's live preview. `TerminalPreview` drops chrome-only rows (frames, rules,
    /// bare prompts) so the preview shows output, not furniture. Returns "" when the PTY was
    /// never started.
    public func recentOutput(lines: Int) -> String {
        screenSnapshot().recentOutput(lines: lines)
    }

    /// The live activity or spinner phrase from the terminal's visible screen, as plain text.
    /// Returns nil when the PTY was never started or no activity indicator is found.
    public func liveActivityLine() -> String? {
        screenSnapshot().liveActivity(agent: agentKind)
    }

    /// Whether the visible screen is an agent's folder-trust dialog. false when the PTY was never
    /// started.
    public func showsTrustPrompt() -> Bool {
        screenSnapshot().showsTrustPrompt()
    }

    /// A signature of the visible screen with live markers removed — the watchdog's progress
    /// signal. Tool output, new lines and status changes change it; a spinner's own timer does
    /// not. "" when the PTY was never started. In-process only: `hashValue` is seeded per launch.
    public func screenSignature() -> String {
        screenSnapshot().progressSignature()
    }

    /// The last `count` non-blank rows of the visible screen, top to bottom — for a log line that
    /// has to show what the screen said.
    public func recentScreenRows(_ count: Int) -> [String] {
        screenSnapshot().recentRows(count)
    }

    private func handleTerminated(_ code: Int32?) {
        onTerminated?(code)
        onProcessReaped?()
        onProcessReaped = nil
    }

    /// Prepend Homebrew's bin dirs to `PATH` if absent, preserving everything else in order.
    static func pathEnsuringHomebrew(_ current: String?) -> String {
        let homebrew = ["/opt/homebrew/bin", "/usr/local/bin"]
        var entries = (current ?? "").split(separator: ":").map(String.init)
        for dir in homebrew.reversed() where !entries.contains(dir) {
            entries.insert(dir, at: 0)
        }
        return entries.joined(separator: ":")
    }
}

/// Bridges SwiftTerm's class-bound `LocalProcessTerminalViewDelegate` (whose callbacks arrive
/// on a private background queue) into plain closures the owning `TerminalSession` marshals to
/// the main actor.
private final class ProcessDelegate: NSObject, LocalProcessTerminalViewDelegate {
    var onExit: (@Sendable (Int32?) -> Void)?

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) { onExit?(exitCode) }
}

/// The terminal view `TerminalSession` hosts.
public final class LinkCTerminalView: LocalProcessTerminalView {
    private var hasDetachedUpdates = false
    private var synchronizedOutput = SynchronizedOutputFilter()
    private var frameEnds = FrameEndScanner()
    private weak var observedWindow: NSWindow?

    /// The most image data one terminal keeps. Agent CLIs draw pictures here, and one process
    /// holds many terminals, so SwiftTerm's 320 MB default per terminal is too much.
    static let imageCacheLimitBytes = 64 * 1024 * 1024

    public override init(frame: NSRect) {
        Self.installScrollWheelOverride
        super.init(frame: frame)
        getTerminal().options.kittyImageCacheLimitBytes = Self.imageCacheLimitBytes
    }

    public required init?(coder: NSCoder) {
        Self.installScrollWheelOverride
        super.init(coder: coder)
        getTerminal().options.kittyImageCacheLimitBytes = Self.imageCacheLimitBytes
    }

    private typealias ScrollWheelIMP = @convention(c) (AnyObject, Selector, NSEvent) -> Void

    /// Over a full-screen program with no mouse reporting the terminal turns the wheel into arrow keys
    /// (SwiftTerm's alternate-screen scrolling). That is the user reading, not typing, so those keys go
    /// out as the terminal's own and never make a worker the user's. SwiftTerm's `scrollWheel(with:)` is
    /// `public`, not `open`, so Swift cannot override it here: the override is added to this class at
    /// run time instead, once, and calls SwiftTerm's.
    private static let installScrollWheelOverride: Void = {
        let selector = #selector(NSResponder.scrollWheel(with:))
        guard let inherited = class_getInstanceMethod(LinkCTerminalView.self, selector) else {
            preconditionFailure("LinkCTerminalView inherits no scrollWheel(with:) to override")
        }
        let swiftTerm = unsafeBitCast(method_getImplementation(inherited), to: ScrollWheelIMP.self)
        let wheelAsOwnInput: @convention(block) (LinkCTerminalView, NSEvent) -> Void = { view, event in
            view.sendingOwnInput { swiftTerm(view, selector, event) }
        }
        guard class_addMethod(LinkCTerminalView.self, selector, imp_implementationWithBlock(wheelAsOwnInput),
                              method_getTypeEncoding(inherited)) else {
            preconditionFailure("LinkCTerminalView already defines scrollWheel(with:)")
        }
    }()

    /// Fired when the user types or pastes into the terminal. Everything the view sends to the
    /// program is either that, text linkC injects (`sendingOwnInput`), the terminal's own reply
    /// to the program's query (a device report, a focus or mouse report), or the arrow keys the
    /// scroll wheel becomes over a full-screen program, and only the first counts.
    var onUserInput: (() -> Void)?
    /// How many of linkC's own sends are in progress: the view is main-actor only, and a send is
    /// synchronous, so the depth says whether the send now reaching the delegate is the user's.
    private var ownSendDepth = 0

    /// Runs `body`, whose sends to the program are linkC's, not the user's.
    func sendingOwnInput(_ body: () -> Void) {
        ownSendDepth += 1
        defer { ownSendDepth -= 1 }
        body()
    }

    /// The terminal's own reply to something the program asked (SwiftTerm routes it through here).
    public override func send(source: Terminal, data: ArraySlice<UInt8>) {
        sendingOwnInput { super.send(source: source, data: data) }
    }

    /// Everything sent to the program passes here, whoever it came from.
    public override func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if ownSendDepth == 0 { onUserInput?() }
        super.send(source: source, data: data)
    }

    /// A program with a screen of its own leaves the terminal nothing to scroll: its bar would be an empty strip. Faded,
    /// not hidden: a hidden one would give its columns to the program, which would lay its screen out again.
    private func showScrollBarOnlyWithHistory() {
        let alpha: CGFloat = getTerminal().isCurrentBufferAlternate ? 0 : 1
        if let bar = scrollBar, bar.alphaValue != alpha { bar.alphaValue = alpha }
    }

    private(set) lazy var scrollBar = subviews.first { $0 is NSScroller }

    /// Told of output, after it is in the terminal.
    var onOutput: (() -> Void)?

    public override func dataReceived(slice: ArraySlice<UInt8>) {
        defer {
            showScrollBarOnlyWithHistory()
            onOutput?()
        }
        guard !isDisplayAttached else {
            // Output that arrives before the visibility notice must still find what hidden output left behind.
            redrawDetachedUpdatesIfNeeded()
            receiveShown(slice)
            return
        }
        let terminal = getTerminal()
        if !hasDetachedUpdates {
            synchronizedOutput.active = terminal.synchronizedOutputActive
        }
        terminal.feed(buffer: synchronizedOutput.filter(slice)[...])
        hasDetachedUpdates = true
    }

    /// Draws with `font`. SwiftTerm answers any font, the one it has included, by resetting the terminal and giving
    /// it the columns of the whole width, scroller and all, and takes them back at its next change of size: an agent
    /// drew its whole screen twice for each switch to it. So the same font does nothing, and a new one is set while
    /// the view has no size, which leaves the one resize that its own frame asks for.
    public func useFont(_ font: NSFont) {
        guard self.font != font else { return }
        measure(with: font)
    }

    private func measure(with font: NSFont) {
        measuredScale = window?.backingScaleFactor
        let size = frame.size
        setFrameSize(.zero)
        self.font = font
        setFrameSize(size)
    }

    /// The scale of the screen the cells were measured for; nil when the view was in no window.
    private var measuredScale: CGFloat?

    /// Cells are whole pixels, so another screen's scale gives them another size.
    public override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        guard let scale = window?.backingScaleFactor, scale != measuredScale ?? NSScreen.main?.backingScaleFactor else { return }
        measure(with: font)
    }

    /// Hands SwiftTerm `slice`, and after each frame of synchronized output that ends in it leaves dirty only the
    /// rows that already were and those the frame changed. SwiftTerm marks the whole screen dirty as a frame ends,
    /// whatever the frame changed, and an agent at work ends one for each step of its spinner.
    ///
    /// Scrolled back, the whole screen stays dirty: SwiftTerm counts the rows it marks from the top of the live
    /// screen, not from the top of what is shown.
    private func receiveShown(_ slice: ArraySlice<UInt8>) {
        let terminal = getTerminal()
        var rest = slice
        for end in frameEnds.ends(in: slice) {
            if end > rest.startIndex { terminal.feed(buffer: rest[..<end]) }
            let wasActive = terminal.synchronizedOutputActive
            let changed = terminal.getUpdateRange()
            terminal.feed(buffer: rest[end...end])
            rest = rest[(end + 1)...]
            // Otherwise no frame ended: none was open, or the bytes were part of something else.
            if wasActive, !terminal.synchronizedOutputActive, !isScrolledBack { setUpdateRange(changed, of: terminal) }
        }
        // Even with nothing left over, the view must hear of the output, to queue the display.
        super.dataReceived(slice: rest)
    }

    /// Asks for one row more above the rows to draw. A tall glyph or stacked accents reach into the row above, and
    /// SwiftTerm allows for that only below. The extra point brings in the row above that one, whose own glyphs may
    /// reach down into it.
    public override func setNeedsDisplay(_ invalidRect: NSRect) {
        // SwiftTerm asks for its first display while it is still being set up, with no terminal yet.
        guard let terminal else {
            super.setNeedsDisplay(invalidRect)
            return
        }
        super.setNeedsDisplay(Self.withRowAbove(invalidRect, rowHeight: bounds.height / CGFloat(terminal.rows), in: bounds))
    }

    static func withRowAbove(_ rect: NSRect, rowHeight: CGFloat, in bounds: NSRect) -> NSRect {
        NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + rowHeight + 1).intersection(bounds)
    }

    private var isScrolledBack: Bool { canScroll && scrollPosition < 1 }

    private func setUpdateRange(_ range: (startY: Int, endY: Int)?, of terminal: Terminal) {
        terminal.clearUpdateRange()
        if let range { terminal.refresh(startRow: range.startY, endRow: range.endY) }
    }

    /// Told whenever this terminal gets the keyboard — a split uses it to follow which pane has focus.
    public var onFocus: (() -> Void)?

    /// Told when the user left-clicks in this terminal. Unlike `onFocus`, a host giving it the keyboard
    /// by itself never reports here, so a split can tell the user's pick from its own.
    public var onClick: (() -> Void)?

    /// SwiftTerm's `becomeFirstResponder` is not `open`, but it sets this to true exactly when the
    /// view accepts the keyboard, so the setter is where a new first responder is seen.
    public override var hasFocus: Bool {
        get { super.hasFocus }
        set {
            super.hasFocus = newValue
            if newValue { onFocus?() }
        }
    }

    public override func mouseDown(with event: NSEvent) {
        onClick?()
        super.mouseDown(with: event)
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observeWindowVisibility()
        redrawDetachedUpdatesIfNeeded()
    }

    public override func viewWillDraw() {
        redrawDetachedUpdatesIfNeeded()
        super.viewWillDraw()
    }

    private var isDisplayAttached: Bool {
        guard let window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible)
    }

    private func observeWindowVisibility() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: observedWindow)
        }
        observedWindow = nil
        guard let window else { return }
        observedWindow = window
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didChangeOcclusionStateNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowVisibilityChanged),
                name: name,
                object: window
            )
        }
    }

    @objc private func windowVisibilityChanged() {
        redrawDetachedUpdatesIfNeeded()
    }

    private func redrawDetachedUpdatesIfNeeded() {
        guard window?.isVisible == true, hasDetachedUpdates else { return }
        hasDetachedUpdates = false
        let terminal = getTerminal()
        // The mode goes in first: with a partial sequence still to be fed, SwiftTerm's parser is
        // mid-sequence, and the mode's own bytes would land inside it.
        restoreSynchronizedOutputMode(of: terminal)
        let held = synchronizedOutput.takeCarry()
        if !held.isEmpty {
            terminal.feed(buffer: held[...])
        }
        terminal.updateFullScreen()
        setNeedsDisplay(bounds)
        // SwiftTerm only reaches feedPrepare/queuePendingDisplay through `dataReceived`.
        // An empty feed deliberately schedules that full dirty range for display; it also
        // resets search/selection, which is correct when a previously hidden terminal returns.
        super.dataReceived(slice: ArraySlice<UInt8>())
    }

    /// Puts SwiftTerm in the synchronized-output mode the hidden stream left the app in, by feeding
    /// it the toggle that hidden output withheld.
    private func restoreSynchronizedOutputMode(of terminal: Terminal) {
        guard terminal.synchronizedOutputActive != synchronizedOutput.active else { return }
        let toggle = synchronizedOutput.active ? "\u{1b}[?2026h" : "\u{1b}[?2026l"
        terminal.feed(buffer: Array(toggle.utf8)[...])
    }
}
