import Foundation

/// The AI CLI agent (or general interactive shell) running in a session.
public enum AgentKind: String, Sendable, CaseIterable, Codable {
    case claude
    case agy
    case cursor
    case codex
    case grok
    case opencode
    case freebuff
    case kilo
    case crush
    case dsh
    case shell

    /// Concise uppercase badge text for pills and cards.
    public var pillText: String {
        switch self {
        case .claude: return "CLAUDE"
        case .agy: return "AGY"
        case .cursor: return "CURSOR"
        case .codex: return "CODEX"
        case .grok: return "GROK"
        case .opencode: return "OPENCODE"
        case .freebuff: return "FREEBUFF"
        case .kilo: return "KILO"
        case .crush: return "CRUSH"
        case .dsh: return "DEEPSEEK"
        case .shell: return "SHELL"
        }
    }

    /// The brand accent color hex string.
    public var brandColorHex: String {
        switch self {
        case .claude: return "#D97757"    // coral
        case .agy: return "#7AA2F7"       // antigravity soft blue
        case .cursor: return "#00E5FF"    // cyan / neon
        case .codex: return "#10A37F"     // openAI emerald
        case .grok: return "#E5E5EA"      // xAI's mark is monochrome; light on the dark panel
        case .opencode: return "#FAB283"  // the accent of OpenCode's default theme
        case .freebuff: return "#FBF0DF"  // warm cream used by Freebuff's own UI
        case .kilo: return "#617A91"      // kilo.ai UI accent
        case .crush: return "#6B50FF"     // Charple, the primary of Crush's own theme
        case .dsh: return "#4D6BFE"       // DeepSeek blue
        case .shell: return "#8E8E93"     // neutral grey
        }
    }

    /// Human-readable display name for menus, dialogs, and prompts.
    public var displayName: String {
        switch self {
        case .claude: return "Claude Code"
        case .agy: return "Antigravity (agy)"
        case .cursor: return "Cursor Agent"
        case .codex: return "Codex"
        case .grok: return "Grok (via Cursor)"
        case .opencode: return "OpenCode"
        case .freebuff: return "Freebuff"
        case .kilo: return "Kilo"
        case .crush: return "Crush"
        case .dsh: return "DeepSeek"
        case .shell: return "Terminal (zsh)"
        }
    }

    /// The short name a sidebar row uses when nothing better names the session.
    public var shortName: String {
        switch self {
        case .claude: return "Claude"
        case .agy: return "agy"
        case .cursor: return "Cursor"
        case .codex: return "Codex"
        case .grok: return "Grok"
        case .opencode: return "OpenCode"
        case .freebuff: return "Freebuff"
        case .kilo: return "Kilo"
        case .crush: return "Crush"
        case .dsh: return "DeepSeek"
        case .shell: return "Terminal"
        }
    }

    /// The variable linkC sets on a terminal whose agent runs on another agent's CLI. Grok runs
    /// Cursor's, so this is how linkC's tool server tells a Grok worker from Cursor.
    public static let workerEnvironmentKey = "LINKC_WORKER"

    /// Every agent that can take a task: all but a plain shell, in declaration order.
    public static var peers: [AgentKind] { allCases.filter { $0 != .shell } }

    /// `peers` as text, for tool descriptions and errors: "claude, agy, cursor, codex, grok, opencode, crush, dsh".
    public static var peerList: String { peers.map(\.rawValue).joined(separator: ", ") }

    /// Agents every launch names a model for, a tier or not, because their CLI's own default is not
    /// theirs: Grok's Cursor defaults to Auto, OpenCode and Kilo run a session whose model they do
    /// not know on whatever they pick, which may not be free, and Crush runs the user's own large
    /// model, which may be a paid one. dsh's REPL takes its model as a flag, so every launch names the
    /// tier's free one.
    public static let alwaysNamesModel: Set<AgentKind> = [.grok, .opencode, .kilo, .crush, .dsh]

    public var isLongTaskOnly: Bool { self == .freebuff }
}

/// Metadata and argument specifications for AI CLI agents.
public struct AgentDescriptor: Sendable {
    public let kind: AgentKind
    public let binaryName: String
    public let defaultCandidatePaths: [String]
    public let yoloFlags: [String]
    public let continueArgs: [String]
    public let resumeArgs: [String]

    public static func descriptor(for kind: AgentKind) -> AgentDescriptor {
        let home = FileManager.default.homeDirectoryForCurrentUser.path as NSString
        switch kind {
        case .claude:
            return AgentDescriptor(
                kind: .claude,
                binaryName: "claude",
                defaultCandidatePaths: ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"],
                yoloFlags: ["--dangerously-skip-permissions"],
                continueArgs: ["--continue"],
                resumeArgs: ["--resume"]
            )
        case .agy:
            return AgentDescriptor(
                kind: .agy,
                binaryName: "agy",
                defaultCandidatePaths: [
                    home.appendingPathComponent(".local/bin/agy"),
                    "/opt/homebrew/bin/agy",
                    "/usr/local/bin/agy"
                ],
                yoloFlags: ["--dangerously-skip-permissions"],
                continueArgs: ["--continue"],
                resumeArgs: ["--conversation"]
            )
        case .cursor:
            return AgentDescriptor(
                kind: .cursor,
                binaryName: "cursor",
                defaultCandidatePaths: [
                    home.appendingPathComponent(".local/bin/cursor"),
                    "/usr/local/bin/cursor",
                    "/Applications/Cursor.app/Contents/Resources/app/bin/cursor"
                ],
                yoloFlags: ["agent", "--yolo", "--trust", "--approve-mcps"],
                continueArgs: ["--continue"],
                resumeArgs: ["--resume"]
            )
        case .codex:
            return AgentDescriptor(
                kind: .codex,
                binaryName: "codex",
                defaultCandidatePaths: ["/opt/homebrew/bin/codex", "/usr/local/bin/codex"],
                // Without the update check: when a newer release is out, Codex opens on an
                // "update available" prompt, and the first text linkC types into the session — a
                // worker's task — chose "Update now", so Codex updated itself and exited.
                yoloFlags: ["--dangerously-bypass-approvals-and-sandbox", "-c", "check_for_update_on_startup=false"],
                continueArgs: ["resume", "--last"],
                resumeArgs: ["resume"]
            )
        case .grok:
            // Grok runs on the Cursor plan through Cursor's own CLI; `environment(for:home:)` is
            // what sets a Grok terminal apart from a Cursor one.
            let cursor = descriptor(for: .cursor)
            return AgentDescriptor(
                kind: .grok,
                binaryName: cursor.binaryName,
                defaultCandidatePaths: cursor.defaultCandidatePaths,
                yoloFlags: cursor.yoloFlags,
                continueArgs: cursor.continueArgs,
                resumeArgs: cursor.resumeArgs
            )
        case .opencode:
            return AgentDescriptor(
                kind: .opencode,
                binaryName: "opencode",
                defaultCandidatePaths: [
                    "/opt/homebrew/bin/opencode",
                    "/usr/local/bin/opencode",
                    home.appendingPathComponent(".opencode/bin/opencode")
                ],
                // A private server for this session, so its environment — the model and linkC's tools in
                // `OPENCODE_CONFIG_CONTENT`, `LINKC_SESSION` — reaches it; the shared background service has
                // the environment of whatever started it. Every permission approved that the config does not deny.
                yoloFlags: ["--standalone", "--auto"],
                // OpenCode's own `--continue` takes the newest conversation of the whole project (every
                // worktree of the repo). linkC passes `--session <id>` instead, only to reopen the exact
                // conversation it chose, after checking which model that conversation last ran on
                // (AppCoordinator.openCodeConversation). A new conversation gets no `--session`: OpenCode's
                // free tier refuses a conversation created through one.
                continueArgs: [],
                resumeArgs: []
            )
        case .freebuff:
            return AgentDescriptor(
                kind: .freebuff,
                binaryName: "freebuff",
                defaultCandidatePaths: [
                    home.appendingPathComponent(".local/bin/freebuff"),
                    "/opt/homebrew/bin/freebuff",
                    "/usr/local/bin/freebuff"
                ],
                yoloFlags: [],
                continueArgs: ["--continue"],
                resumeArgs: ["--continue"]
            )
        case .kilo:
            return AgentDescriptor(
                kind: .kilo,
                binaryName: "kilo",
                defaultCandidatePaths: [
                    "\(home)/.kilo/bin/kilo",
                    "/opt/homebrew/bin/kilo",
                    "/usr/local/bin/kilo"
                ],
                // Every permission approved that the config does not deny. Kilo 7.8.27 has no
                // `--standalone`; `--auto` is the yolo flag.
                yoloFlags: ["--auto"],
                // linkC never resumes a Kilo conversation: it would run on whatever model it last
                // used, which linkC cannot see and which may not be free. Continue, Resume and a
                // restore open a new conversation instead (AppCoordinator.launch).
                continueArgs: [],
                resumeArgs: []
            )
        case .crush:
            return AgentDescriptor(
                kind: .crush,
                binaryName: "crush",
                defaultCandidatePaths: [
                    "/opt/homebrew/bin/crush",
                    "/usr/local/bin/crush",
                    home.appendingPathComponent(".local/bin/crush"),
                    home.appendingPathComponent("go/bin/crush")
                ],
                // Every permission prompt skipped; Crush still blocks dangerous commands (`-y`, not `-yy`).
                yoloFlags: ["--yolo"],
                // linkC never resumes a Crush conversation: `--continue` and `--session` reopen it on
                // the model it last ran, which linkC cannot see and which may not be free. Continue,
                // Resume and a restore open a new conversation instead (AppCoordinator.launch).
                continueArgs: [],
                resumeArgs: []
            )
        case .dsh:
            // dsh has no terminal UI of its own: the terminal runs linkC's REPL, `linkc-cli dsh`
            // (`DshCommand`), which runs `dsh` once per message. The REPL is the bundled CLI: the running
            // app's own first, then the `~/.local/bin/linkc` link. Each is checked by `LinkCCLI.validate`,
            // as a link can lead to the app itself; `resolveExecutable` also needs `dsh` on the PATH.
            return AgentDescriptor(
                kind: .dsh,
                binaryName: LinkCCLI.binaryName,
                defaultCandidatePaths: LinkCCLI.candidates(ownExecutable: Bundle.main.executableURL, home: home as String),
                yoloFlags: ["dsh"],
                // linkC reopens a dsh session by the id the REPL recorded (`--resume <id>`, added at
                // launch); without one it starts a new session.
                continueArgs: [],
                resumeArgs: []
            )
        case .shell:
            return AgentDescriptor(
                kind: .shell,
                binaryName: "zsh",
                defaultCandidatePaths: ["/bin/zsh", "/bin/bash"],
                yoloFlags: [],
                continueArgs: [],
                resumeArgs: []
            )
        }
    }

    /// Build CLI arguments for launching the specified agent in `mode`. For Codex, `sessionId`
    /// also names the session to linkC's tool server: Codex serves every terminal's MCP servers
    /// from one shared daemon, so the server can't find its session by walking up the process
    /// tree. `browser`'s variables go to the user's own agent-browser server the same way. The
    /// overrides go before `resume`, like every other flag.
    public static func arguments(
        for kind: AgentKind,
        mode: LaunchMode,
        sessionId: String? = nil,
        browser: SharedBrowserLease? = nil
    ) -> [String] {
        let desc = descriptor(for: kind)
        var args = desc.yoloFlags
        if kind == .codex, let sessionId {
            args += ["-c", "mcp_servers.\(MCPRegistrar.serverName).env.LINKC_SESSION=\"\(sessionId)\""]
        }
        if kind == .codex, let browser {
            for (key, value) in browser.environment.sorted(by: { $0.key < $1.key }) {
                args += ["-c", "mcp_servers.\(browser.server.name).env.\(key)=\"\(value)\""]
            }
        }
        switch mode {
        case .new:
            break
        case .continueLast:
            args.append(contentsOf: desc.continueArgs)
        case .resume:
            args.append(contentsOf: desc.resumeArgs)
        }
        return args
    }

    /// The name of Grok's own Cursor folder in the user's home.
    public static let grokConfigFolderName = ".cursor-grok"

    /// Grok's own Cursor folder: its chats and its saved default model, kept out of `~/.cursor`.
    /// Cursor's CLI saves every `--model` it is given as its default, so without this folder each
    /// Grok launch would move the user's own Cursor default to Grok.
    public static func grokConfigDirectory(home: URL) -> URL {
        home.appendingPathComponent(grokConfigFolderName, isDirectory: true)
    }

    /// The variable that keeps OpenCode from opening on its "Update Available" dialog.
    public static let openCodeAutoUpdateKey = "OPENCODE_DISABLE_AUTOUPDATE"

    /// The variable OpenCode reads inline config from, merged over its `opencode.json`.
    public static let openCodeConfigContentKey = "OPENCODE_CONFIG_CONTENT"

    /// OpenCode's agents that run on the session's model (`opencode debug agents --standalone`, 2.2.5),
    /// less `title`, which runs on the user's own small model. OpenCode's TUI takes an agent's own
    /// `model` ahead of the top-level one, so linkC pins each of them.
    public static let openCodeAgents = ["build", "compaction", "explore", "general", "plan", "summary"]

    /// Every agent Kilo has built in (`kilo agent list`, 7.8.27). Kilo's TUI takes `agent.<name>.model`
    /// ahead of the pick it persisted and the top-level `model`, so linkC pins each of them.
    public static let kiloAgents = [
        "ask", "code", "compaction", "debug", "explore", "general", "orchestrator", "plan", "summary", "title"
    ]

    /// The variable that keeps Kilo from opening on its "Update Available" dialog.
    public static let kiloAutoUpdateKey = "KILO_DISABLE_AUTOUPDATE"

    /// The variable Kilo reads inline config from, merged over its `kilo.jsonc`.
    public static let kiloConfigContentKey = "KILO_CONFIG_CONTENT"

    /// What `kind`'s terminal needs beyond `LINKC_SESSION`. Grok: its own Cursor folder, and the
    /// mark linkC's tool server reads to tell it from Cursor. OpenCode/Kilo: no update dialog — with a
    /// newer release out, they open on one, and the first text linkC types (a worker's task)
    /// would answer it. linkC adds their inline tool config at launch.
    public static func environment(for kind: AgentKind, home: URL) -> [String: String] {
        switch kind {
        case .grok:
            return [
                "CURSOR_CONFIG_DIR": grokConfigDirectory(home: home).path,
                AgentKind.workerEnvironmentKey: AgentKind.grok.rawValue
            ]
        case .opencode:
            return [openCodeAutoUpdateKey: "1"]
        case .kilo:
            return [kiloAutoUpdateKey: "1"]
        default:
            return [:]
        }
    }

    /// How a session's shared-browser variables reach its agent-browser server.
    public enum BrowserDelivery: Sendable, Equatable {
        /// In the terminal's environment, which the agent hands to the servers it starts.
        case terminalEnvironment
        /// As `-c mcp_servers.<server>.env.<KEY>=…` overrides: Codex gives its servers only their
        /// entry's own `env`.
        case codexOverrides
        /// In the server's entry in the inline config (`OPENCODE_CONFIG_CONTENT`, `KILO_CONFIG_CONTENT`).
        case inlineConfig
    }

    /// Nil for an agent whose servers cannot get them: cursor-agent (Cursor, Grok) and Freebuff start
    /// their MCP servers with only HOME, LOGNAME, PATH, SHELL, TERM, USER (and TMPDIR), and passing them
    /// through their config would mean rewriting the user's own server entry.
    public static func browserDelivery(for kind: AgentKind) -> BrowserDelivery? {
        switch kind {
        case .claude, .agy, .crush: return .terminalEnvironment
        case .codex: return .codexOverrides
        case .opencode, .kilo: return .inlineConfig
        case .cursor, .grok, .freebuff, .dsh, .shell: return nil
        }
    }

    /// Resolve an absolute executable path on disk for the agent.
    public static func resolveExecutable(for kind: AgentKind, fileManager: FileManager = .default) -> String? {
        // dsh runs through linkC's own CLI, which can do nothing without `dsh` itself.
        if kind == .dsh {
            return try? resolveDshREPL(fileManager: fileManager)
        }
        let desc = descriptor(for: kind)
        for path in desc.defaultCandidatePaths {
            if fileManager.isExecutableFile(atPath: path) {
                return path
            }
        }
        return nil
    }

    /// The program a dsh terminal runs: linkC's own CLI, as its real file, checked by `LinkCCLI`. Throws,
    /// saying why, when `dsh` is not installed or no candidate is linkC's CLI; nothing else is ever run.
    public static func resolveDshREPL(fileManager: FileManager = .default) throws -> String {
        guard DshInstall.resolve(fileManager: fileManager) != nil else {
            throw LinkCError.process("dsh was not found; install it with \(DshInstall.installCommand)")
        }
        return try LinkCCLI.resolve(candidates: descriptor(for: .dsh).defaultCandidatePaths,
                                    ownExecutable: Bundle.main.executablePath, fileManager: fileManager)
    }
}
