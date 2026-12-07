import Foundation
import Observation

/// Drives dev terminals — plain login shells for running local servers. Deliberately a
/// sibling of `AppCoordinator`, not part of it: shells need none of the claude plumbing
/// (hooks, settings composition, manifest, notifications, usage). The two share exactly one
/// thing — the `TerminalSessionManager` — so both kinds of terminal live under the panel's
/// single selection cursor and render through the same hero. (An agent the user starts in one of these
/// terminals is adopted by `AppCoordinator` as a session under the terminal's own id.)
@MainActor
@Observable
public final class ShellCoordinator {
    public let store = ShellTerminalStore()

    private let terminals: TerminalSessionManager
    private let shellPath: () -> String
    /// What a Claude the user started in one of these terminals reports doing.
    @ObservationIgnored
    private let claudeActivity: ClaudeActivityReader
    let manifest: ShellManifest?
    /// Shells remembered from a previous run — restorable rows, not live ones. Kept in
    /// sync with the manifest so the UI can observe one source.
    public private(set) var restorables: [RestorableShell] = []
    /// Told the id of a shell whose process has exited, just before its row reads as exited: the coordinator
    /// that made a session of the agent running in it ends that session first.
    @ObservationIgnored
    public var onExit: ((String) -> Void)?
    /// Told the id of a terminal each time the user types into it (not for what linkC types): the coordinator
    /// that made a session of the agent running in it keeps off the terminal while they do.
    @ObservationIgnored
    public var onUserInput: ((String) -> Void)?
    /// Ids whose folder read failed and was logged. Cleared on the next successful read, so a
    /// failure is logged once, not every second. Bookkeeping only — nothing observes it, and it
    /// must not invalidate `ShellCoordinator`'s observers on every tick.
    @ObservationIgnored
    private var unreadableDirectories: Set<String> = []

    public init(
        terminals: TerminalSessionManager,
        manifestDir: URL? = nil,
        shellPath: @escaping () -> String = { ShellResolver.loginShell() },
        claudeActivity: ClaudeActivityReader = ClaudeActivityReader()
    ) {
        self.terminals = terminals
        self.shellPath = shellPath
        self.claudeActivity = claudeActivity
        self.manifest = manifestDir.map { ShellManifest(directory: $0) }
        // Everything the manifest already holds is from a previous run — nothing is live
        // yet, so all of it surfaces as restorable.
        self.restorables = manifest?.entries ?? []
    }

    /// Open the user's login shell in `cwd` — interactive when `command` is nil, otherwise
    /// running `command` through `-l -c` (PATH/dotfiles still load; the terminal becomes a
    /// normal exited card when the command ends — this is how "view logs" rides on dev
    /// terminals). Selected on creation, same UX as a new claude session. Fail loud: a
    /// failed spawn removes the terminal and rethrows.
    @discardableResult
    public func launch(
        cwd: String,
        command: String? = nil,
        title: String? = nil,
        agent: AgentKind = .shell,
        id: String? = nil
    ) throws -> ShellRow {
        let id = id ?? UUID().uuidString
        let title = title ?? ShellTitle.name(forDirectory: cwd, home: NSHomeDirectory())
        let shell = shellPath()

        let terminal = terminals.makeSession(id: id, cwd: cwd, title: title, agentKind: agent)
        terminal.onTerminated = { [weak self] rawStatus in
            // The session an agent in this shell was adopted as ends before the row reads as exited.
            self?.onExit?(id)
            // Keeps the row (and the terminal's scrollback): a dead dev server stays
            // visible and inspectable until the user dismisses it.
            self?.store.markExited(id: id, code: Self.decodeWaitStatus(rawStatus))
            // Stamp it restorable: the shell is dead, so a later run can offer it back.
            self?.manifest?.markEnded(id: id, at: Date())
        }
        terminal.onUserInput = { [weak self] in self?.onUserInput?(id) }
        do {
            try terminal.start(
                executable: shell,
                args: command.map { ["-l", "-c", $0] } ?? [],
                // The shell's id is the session an agent started in it is adopted as, so the agent and its
                // `linkc-mcp` child resolve to that session (`MCPServer.callerSessionId`).
                env: ["LINKC_SESSION": id],
                execName: command == nil ? ShellResolver.loginArgv0(for: shell) : nil
            )
        } catch {
            terminals.remove(id)
            throw error
        }
        manifest?.upsert(RestorableShell(
            id: id,
            cwd: cwd,
            title: title,
            command: command,
            wasActiveOnQuit: true,
            detectedAgent: agent == .shell ? nil : agent,
            endedAt: nil
        ))
        let row = store.add(id: id, cwd: cwd, title: title, command: command)
        if agent != .shell {
            store.updateDetectedAgent(id: id, agent: agent)
        }
        syncRestorables()   // after the row exists: a live shell is not restorable
        return row
    }

    /// Automatically revive shells that were running when the app quit or were unended.
    public func restoreActiveShells() {
        guard let manifest else { return }
        let toRestore = manifest.entries.filter { $0.wasActiveOnQuit || $0.endedAt == nil }
        for var entry in toRestore {
            entry.wasActiveOnQuit = false
            if FileManager.default.fileExists(atPath: entry.cwd) {
                // A fresh shell, so no agent runs in it yet: sampling finds one if its command starts one.
                // Seeding the old agent would pin the terminal to it, since a terminal falls back to the
                // kind it launched as.
                if (try? launch(
                    cwd: entry.cwd,
                    command: entry.command,
                    title: entry.title,
                    id: entry.id
                )) == nil {
                    manifest.upsert(entry)
                }
            } else {
                manifest.upsert(entry)
            }
        }
        syncRestorables()
    }

    /// Sample active foreground agents across all live shell terminals, and what a Claude among them
    /// reports doing: the terminal then reads as that agent.
    public func sampleAgents() {
        for row in store.rows {
            if let terminal = terminals.session(id: row.id) {
                let sampled = terminal.sampleForegroundAgent()
                let agent = sampled == .shell ? nil : sampled
                let activity = agent == .claude && terminal.isRunning
                    ? claudeActivity.activity(underShell: terminal.processId) : nil
                store.updateDetectedAgent(id: row.id, agent: agent, activity: activity)
            }
        }
    }

    /// Follows each running shell into the folder it is now in after a `cd`. The row's folder,
    /// and a plain terminal's name, update, and the manifest remembers the new folder so a
    /// restore reopens there. Runs from the sweep while the panel is visible or a torn-off window is open,
    /// and once more at quit. Command terminals (relaunch and restore re-run their command in the stored
    /// folder) are skipped outright — the shell underneath them may `cd`, but the terminal itself must
    /// not follow it.
    public func sampleDirectories() {
        let runningIds = Set(store.rows.filter { $0.state == .running }.map(\.id))
        unreadableDirectories.formIntersection(runningIds)
        for row in store.rows where row.state == .running {
            guard row.command == nil else { continue }
            guard let terminal = terminals.session(id: row.id), terminal.isRunning, terminal.processId > 0 else { continue }
            guard let raw = ProcessSnooper.currentDirectory(ofPid: terminal.processId) else {
                if unreadableDirectories.insert(row.id).inserted {
                    NSLog("[linkC] shell %@: could not read the folder of pid %d", row.id, terminal.processId)
                }
                continue
            }
            unreadableDirectories.remove(row.id)
            // The kernel resolves every symlink in the path; `row.cwd` may not be resolved (it's
            // whatever the terminal was launched with, or last `cd`'d to). Comparing the raw
            // kernel path against `row.cwd`'s OWN canonical form tells a real `cd` apart from a
            // symlinked launch folder that merely reads back resolved — e.g. `/tmp` is itself a
            // symlink to `/private/tmp`. `standardizingPath` isn't enough here: it only special
            // -cases a handful of paths like `/private/tmp` back to `/tmp`, not an arbitrary
            // symlink such as `~/Desktop/projects` -> `~/Projects`.
            if ProcessSnooper.canonicalPath(row.cwd) == raw { continue }
            let directory = (raw as NSString).standardizingPath
            guard let updated = store.updateDirectory(id: row.id, to: directory) else { continue }
            manifest?.upsert(RestorableShell(
                id: updated.id,
                cwd: updated.cwd,
                title: updated.title,
                command: updated.command,
                wasActiveOnQuit: true,
                detectedAgent: updated.detectedAgent,
                endedAt: nil
            ))
        }
    }

    /// Snapshot all running shells to the manifest before shutdown.
    public func prepareForShutdown() {
        for row in store.rows where row.state == .running {
            manifest?.upsert(RestorableShell(
                id: row.id,
                cwd: row.cwd,
                title: row.title,
                command: row.command,
                wasActiveOnQuit: true,
                detectedAgent: row.detectedAgent,
                endedAt: nil
            ))
        }
    }

    /// Re-open a shell remembered from a previous run: a fresh shell in its folder (and
    /// its command, for command-mode shells). The card is consumed either way — a failed
    /// launch rethrows, and the entry is already gone, matching session restore.
    @discardableResult
    public func restore(_ shell: RestorableShell) throws -> ShellRow {
        // Remove only after a successful launch: a throw (folder on an unmounted volume,
        // say) must leave the card recoverable rather than erasing it.
        let row = try launch(cwd: shell.cwd, command: shell.command, title: shell.title)
        manifest?.remove(id: shell.id)
        syncRestorables()
        return row
    }

    /// Drop a remembered shell without launching it (the user dismissed the card).
    public func forget(_ shell: RestorableShell) {
        manifest?.remove(id: shell.id)
        syncRestorables()
    }

    /// Restorables are the remembered shells that aren't currently live — the same
    /// live-minus-manifest split the session side uses. Without the filter, launching a
    /// shell would immediately also list it as restorable.
    private func syncRestorables() {
        let liveIds = Set(store.rows.map(\.id))
        let next = (manifest?.entries ?? []).filter { !liveIds.contains($0.id) }
        if next != restorables { restorables = next }
    }

    /// Re-open an exited terminal's folder in a fresh shell (dev servers "restore" by
    /// re-running, not resuming). The old row and scrollback are replaced.
    @discardableResult
    public func relaunch(_ row: ShellRow) throws -> ShellRow {
        dismiss(row.id)
        return try launch(cwd: row.cwd, command: row.command, title: row.title)
    }

    /// Kill a RUNNING terminal and update manifest entry.
    public func stop(_ id: String) {
        terminals.terminate(id)
        store.remove(id: id)
        manifest?.markEnded(id: id, at: Date())
        syncRestorables()
    }

    /// Drop an EXITED terminal (row + kept scrollback). No-op while it's still running —
    /// stopping a live shell is `stop`'s explicit job, never a side effect of dismissal.
    public func dismiss(_ id: String) {
        guard case .exited = store.row(id: id)?.state else { return }
        terminals.remove(id)
        store.remove(id: id)
        manifest?.remove(id: id)
        syncRestorables()
    }

    /// SwiftTerm's forkpty path reports the RAW waitpid status (exit 1 arrives as 256).
    /// Decode: a normal exit (low bits clear) yields WEXITSTATUS; a signal death yields nil —
    /// the UI only distinguishes clean (0) from not (non-zero or nil), and a signal has no
    /// meaningful exit code anyway.
    static func decodeWaitStatus(_ raw: Int32?) -> Int32? {
        guard let raw else { return nil }
        guard raw & 0x7f == 0 else { return nil }
        return (raw >> 8) & 0xff
    }
}
