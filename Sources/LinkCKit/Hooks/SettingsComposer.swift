import Foundation

/// Produces the per-session settings JSON passed via `claude --settings`.
/// Deep-merges the user's global + project settings with linkC's hooks so a linkC
/// session behaves identically to a normal one, plus reports its lifecycle.
public enum SettingsComposer {
    /// The Claude Code events that get exactly one linkC http hook entry, with no matcher.
    private static let singleEntryEvents: [(claudeEvent: String, kind: HookEventKind)] = [
        ("UserPromptSubmit", .userPromptSubmit),
        ("Stop", .stop),
        ("StopFailure", .stopFailure),   // API-error turn end — without it, sessions stick at "working"
        ("SessionEnd", .sessionEnd),
        // An answered permission prompt resumes the turn silently — without these, sessions
        // stick at "needs permission" until the turn ends.
        ("PostToolUse", .toolFinished),
        ("PostToolUseFailure", .toolFinished),
        // Asked before a permission prompt goes up. linkC answers in a project whose prompts you had it accept.
        ("PermissionRequest", .permissionRequest),
    ]

    /// The CLI holds a permission prompt back until linkC has answered, and gives up on a hook after ten minutes
    /// by default. linkC answers at once, so one that has stopped answering is not waited for.
    private static let permissionTimeoutSeconds = 5

    /// The hooks block linkC injects, pointing every relevant event at the local server.
    public static func linkcHooks(port: UInt16, token: String) -> [String: Any] {
        var hooks: [String: Any] = [:]
        for (claudeEvent, kind) in singleEntryEvents {
            hooks[claudeEvent] = [matcherBlock(matcher: nil, kind: kind, port: port, token: token)]
        }
        // Claude Code never sends an http SessionStart hook; a new session's start is how linkC
        // learns it is ready for a task. Not after a compaction: that can come mid-turn, while the
        // session is still busy.
        hooks["SessionStart"] = [[
            "matcher": "startup|resume|clear",
            "hooks": [["type": "command", "command": sessionStartCommand(port: port, token: token)]],
        ]]
        // Notification fans out to two matchers depending on why Claude is idle.
        hooks["Notification"] = [
            matcherBlock(matcher: "permission_prompt", kind: .notificationPermission, port: port, token: token),
            matcherBlock(matcher: "idle_prompt", kind: .notificationIdle, port: port, token: token),
        ]
        return hooks
    }

    /// Deep-merge user + project settings with linkC hooks. Appends to existing hook
    /// arrays rather than clobbering them. Adds linkC's status line, which reports into
    /// `statusLineFile`. When any settings layer — including the project's local settings,
    /// which Claude applies itself — sets its own status line, linkC's runs it too: the status
    /// line the user sees is theirs. A status line with a blank command is the user's choice of
    /// none, so linkC's silent one is added, as when no layer sets one. Throws when the status
    /// line that wins has no command at all, and names the settings file it is in when `files` says
    /// where each layer was read from. The session starts without the servers in `deniedToolServers`, on top of those
    /// the settings deny themselves.
    public static func compose(
        userSettings: Data?, projectSettings: Data?, projectLocalSettings: Data? = nil,
        port: UInt16, token: String, statusLineFile: URL,
        files: (user: URL, project: URL, projectLocal: URL)? = nil,
        deniedToolServers: [String] = []
    ) throws -> Data {
        let user = try decodeLayer("user", userSettings, file: files?.user)
        let project = try decodeLayer("project", projectSettings, file: files?.project)
        let projectLocal = try decodeLayer("project local", projectLocalSettings, file: files?.projectLocal)

        // Merge everything EXCEPT hooks with last-writer-wins (project over user). The
        // `hooks` object is special-cased: a generic deep merge would let the project's
        // array for an event replace the user's, silently dropping the user's hook for any
        // event they both define. Instead, each event's arrays are concatenated so hooks
        // from user, project, and linkC all survive.
        let userHooks = user.settings["hooks"] as? [String: Any] ?? [:]
        let projectHooks = project.settings["hooks"] as? [String: Any] ?? [:]

        var merged = deepMerge(user.settings, overlay: project.settings)
        let userAndProjectHooks = concatHookArrays(base: userHooks, appending: projectHooks)
        merged["hooks"] = concatHookArrays(base: userAndProjectHooks, appending: linkcHooks(port: port, token: token))

        // The CLI applies project local over project over user, and `--settings` over all three.
        if let own = try ownStatusLine(layers: [projectLocal, project, user]) {
            var passedThrough = own.statusLine
            passedThrough["command"] = statusLineCommand(writingTo: statusLineFile, thenRunning: own.command)
            merged["statusLine"] = passedThrough
        } else {
            merged["statusLine"] = statusLine(reportingTo: statusLineFile)
        }

        if !deniedToolServers.isEmpty {
            merged["deniedMcpServers"] = (merged["deniedMcpServers"] as? [Any] ?? []) + deniedToolServers.map { ["serverName": $0] }
        }

        guard JSONSerialization.isValidJSONObject(merged) else {
            throw LinkCError.parse("composed settings could not be represented as JSON")
        }
        do {
            return try JSONSerialization.data(withJSONObject: merged, options: [.prettyPrinted, .sortedKeys])
        } catch {
            throw LinkCError.parse("failed to serialize composed settings: \(error)")
        }
    }

    /// The status line linkC adds when no settings layer has one, or the one that wins has a blank
    /// command: it writes Claude's status JSON into `file` and prints nothing, so no status row
    /// appears. Any status line makes Claude drop the "esc to interrupt" hint from its footer; Esc
    /// itself still works.
    public static func statusLine(reportingTo file: URL) -> [String: Any] {
        ["type": "command", "command": statusLineCommand(writingTo: file)]
    }

    /// linkC's SessionStart hook: `curl` posts the CLI's hook input (its stdin) to the hook server with the
    /// same headers an `http` hook carries. It prints nothing, because the CLI adds a SessionStart hook's
    /// output to the conversation, and it fails with curl's error on stderr when the server does not answer.
    /// It ignores any proxy in the session's environment, which curl would otherwise use even for 127.0.0.1.
    static func sessionStartCommand(port: UInt16, token: String) -> String {
        "/usr/bin/curl -sS -f -o /dev/null --max-time 5 --noproxy '*'"
            + " -H 'Content-Type: application/json'"
            + " -H " + shellQuoted("X-LinkC-Event: \(HookEventKind.sessionStart.rawValue)")
            + " -H " + shellQuoted("X-LinkC-Token: \(token)")
            + #" -H "X-LinkC-Session: $LINKC_SESSION""#
            + " -H \"\(SessionLaunches.header): $\(SessionLaunches.environmentKey)\""
            + " --data-binary @- "
            + shellQuoted("http://127.0.0.1:\(port)/hook")
    }

    /// Claude starts a status line as `/bin/sh -c <command>` for each refresh and pipes one line of
    /// status JSON into it. This is shell builtins only (`read`, `[`, `printf`, and a redirect), so
    /// the shell Claude already starts is the only process a refresh costs; the earlier `curl` was a
    /// second one every time, in every hooked session. It is POSIX, not a bash-ism, so it does not
    /// depend on which shell `sh` is.
    ///
    /// - The line goes into the file with its line end, in one `printf`, so a reader can tell a
    ///   whole report from one it caught mid-write (`StatusLineFile`).
    /// - Nothing on stdin writes nothing: an empty read must not blank the last report.
    /// - Everything the shell would print is discarded, and the command never waits for the CLI to
    ///   close its end of the pipe: it must never block, fail, or show anything during a turn.
    public static func statusLineCommand(writingTo file: URL) -> String {
        #"{ IFS= read -r l; [ -z "$l" ] || printf '%s\n' "$l" >"# + shellQuoted(file.path) + #"; } 2>/dev/null"#
    }

    /// The same writer, then the user's own status-line command run on the same input, so their
    /// status line looks and works as it does without linkC: the line the writer read goes to
    /// `userCommand` as its stdin, and its stdout and stderr are the CLI's. The command is on lines
    /// of its own so one that ends in a `# comment` or a `&` cannot reach the closing brace. The
    /// `printf` that feeds it has its stderr discarded: a command that ends without reading its input
    /// breaks that pipe, and the shell's "Broken pipe" is not the user's to see in their status line.
    static func statusLineCommand(writingTo file: URL, thenRunning userCommand: String) -> String {
        statusLineCommand(writingTo: file) + #"; { printf '%s\n' "$l"; } 2>/dev/null | {"# + "\n" + userCommand + "\n}"
    }

    /// `text` as one single-quoted shell word, whatever it contains.
    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// The `statusLine` the agent CLI would run without linkC: the one set by the first of `layers`
    /// (highest precedence first) that sets one, where an explicit `null` sets nothing. nil when no
    /// layer sets one, or when the one that does has a blank command: that layer says the user has no
    /// status line, and the layers below it do not get a say. Throws when that status line has no
    /// command at all: guessing one would hide the mistake.
    private static func ownStatusLine(layers: [Layer]) throws -> (statusLine: [String: Any], command: String)? {
        for layer in layers {
            guard let value = layer.settings["statusLine"], !(value is NSNull) else { continue }
            guard let statusLine = value as? [String: Any], let command = statusLine["command"] as? String else {
                throw LinkCError.parse(
                    "the \(layer.label) settings' statusLine has no command" + (layer.file.map { " (\($0.path))" } ?? ""))
            }
            return command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : (statusLine, command)
        }
        return nil
    }

    // MARK: - linkcHooks construction

    private static func matcherBlock(matcher: String?, kind: HookEventKind, port: UInt16, token: String) -> [String: Any] {
        var hook: [String: Any] = [
            "type": "http",
            "url": "http://127.0.0.1:\(port)/hook",
            "headers": [
                "X-LinkC-Session": "$LINKC_SESSION",
                SessionLaunches.header: "$\(SessionLaunches.environmentKey)",
                "X-LinkC-Event": kind.rawValue,
                // Per-run shared secret: the server drops events without it, so no
                // other local process can spoof session state at the loopback port.
                "X-LinkC-Token": token,
            ],
            "allowedEnvVars": ["LINKC_SESSION", SessionLaunches.environmentKey],
        ]
        if kind == .permissionRequest { hook["timeout"] = permissionTimeoutSeconds }
        var block: [String: Any] = ["hooks": [hook]]
        if let matcher {
            block["matcher"] = matcher
        }
        return block
    }

    // MARK: - Settings decoding

    /// One settings file's object, with the name it goes by in an error message and the file it was read
    /// from, when known.
    private typealias Layer = (label: String, file: URL?, settings: [String: Any])

    /// nil/empty settings blobs are treated as `{}` — nothing to preserve, nothing to fail on.
    private static func decodeLayer(_ label: String, _ data: Data?, file: URL?) throws -> Layer {
        guard let data, !data.isEmpty else { return (label, file, [:]) }
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw LinkCError.parse("\(label) settings JSON is not an object")
            }
            return (label, file, object)
        } catch let error as LinkCError {
            throw error
        } catch {
            throw LinkCError.parse("failed to decode \(label) settings JSON: \(error)")
        }
    }

    // MARK: - Merging

    /// Generic recursive merge: nested objects merge key-by-key; anything else
    /// (arrays, strings, numbers, ...) in `overlay` wins outright over `base`.
    private static func deepMerge(_ base: [String: Any], overlay: [String: Any]) -> [String: Any] {
        var result = base
        for (key, overlayValue) in overlay {
            if let baseDict = result[key] as? [String: Any], let overlayDict = overlayValue as? [String: Any] {
                result[key] = deepMerge(baseDict, overlay: overlayDict)
            } else {
                result[key] = overlayValue
            }
        }
        return result
    }

    /// Merge two `hooks` objects by CONCATENATING each event's arrays — `base` first, then
    /// `appending` — rather than letting one replace the other. Used to fold user, project,
    /// and linkC hooks together so a linkC session still runs every hook that was configured
    /// for an event, no matter which layer defined it. A non-array value in `appending`
    /// (unexpected shape) overwrites, matching last-writer-wins for malformed input.
    private static func concatHookArrays(base: [String: Any], appending: [String: Any]) -> [String: Any] {
        var result = base
        for (event, value) in appending {
            guard let appendArray = value as? [Any] else {
                result[event] = value
                continue
            }
            let baseArray = result[event] as? [Any] ?? []
            result[event] = baseArray + appendArray
        }
        return result
    }
}
