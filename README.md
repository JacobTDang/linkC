# linkC

linkC is a macOS menu-bar app that runs your AI coding agents side by side. It shows which agents
work and which need you. The agents can hand tasks and messages to each other.

![The linkC panel: projects with their sessions on the left, one needing attention, a Claude Code session at work in the middle, and the inspector with usage meters, tasks and the repo's other sessions on the right](docs/images/panel.png)

## Features

- **One panel for every agent.** Click the menu-bar icon, or set a shortcut in Settings. The panel
  is a monospace terminal UI with three columns: projects with the inspector under them, the open
  tab, and the mod canvas. Settings > Layout puts the inspector back on the right instead.
- **Sessions by project.** Each session and terminal is one line under its project, with a status
  glyph. A coral ◉ means a session needs you. **attention** lists everything that needs you.
- **Orchestrator label.** Right-click a session and choose **Label as orchestrator** to mark it with
  an `orch` tag.
- **Inspector.** Under the projects, the left column shows the usage meters and a session's open
  tasks, each section with an even share of the column. Settings > Layout sets their order, hides
  any of them, and turns on two more: the selected session's status, and the other sessions in its
  repo.
- **Mod canvas.** The right column, where mods draw with `$.canvas.section`. Drag its left edge to
  resize it. **▐** in the hint bar turns it on or off.
- **Usage meters.** The inspector shows each agent's 5-hour and weekly windows as meters. A meter
  turns amber near the limit. An agent at its limit shows a full red bar and when linkC retries it.
- **Tabs.** Each project has its Split, then one tab per session, terminal and app; add the Board
  from `+` (⌘1–⌘9). Drag a tab out of the panel to open it in its own window.
- **Split.** Drag a terminal onto another to show them together, up to eight. Drop on a pane's edge
  to put the new one beside, above or below it. Drag the gaps to resize.
  ![A split of four terminals: Claude Code, Codex, Antigravity waiting on a question, and a dev server](docs/images/split.png)
- **Prompt bar.** ⌘K. Type a task once. linkC shows which agent and model it picks and why. Enter
  opens a session with the task. In a project with a session labelled orchestrator, Enter types your
  text into that session instead and shows it. ⌥Enter sends it and stays where you are. Tab goes on
  to the agents for a new session.
  ![The ⌘K prompt bar under a session: a typed task, and the agent, model and reason linkC picked for it](docs/images/prompt-bar.png)
- **Agents work together.** linkC's MCP server (`linkc-multiplier`) lets agents delegate tasks,
  hand off a session, ask questions across projects, and read the Board. When an agent hits its
  limit, its task moves to another agent.
- **File notices.** When a Claude Code session edits a file another one has read, linkC tells the other
  at its next tool call or prompt. Nothing is typed into its terminal. This covers the sessions linkC
  starts, not a `claude` you type into a terminal. Edits made by shell commands, and by other agents,
  are not seen.
- **Restart.** Right-click a session, then **Restart, keep conversation**, so new settings, plugins or
  a CLI update reach it. If linkC can't bring the conversation back, the menu says why instead. Codex,
  Antigravity, Cursor, Grok and Freebuff restart on their newest conversation in the folder.
- **Hand off.** Right-click a session, then **Hand off to**, to continue its work on another agent.
- **Board.** A diagram of the project's system, kept in `system-map.json`. You and your agents edit
  it together.
- **Restore.** Ended sessions and terminals are listed under **+ new** > **Restore earlier**.
- **Dictation.** ⌥Q types what you say into the prompt of the session on screen; ⌥Q again (or Esc) stops, and you send it with Return. Speech stays on this Mac.
- **Navigation keys.** ⌥S cycles attention; ⌥A goes back and ⌥D goes forward through screen history.
- **Discord.** Post agent events to a Discord channel (Settings > Discord).
- **App tabs.** Open a local web app as a tab. Add `.linkc/app.json` to the app's folder with its
  `name`, `start` command (use `{port}`) and `health` path.
- **Browser.** `+` → Browser runs one headless Chrome for the repository and shows it as a tab you
  can watch and take over. Every agent gets its tools through the `linkc-browser` server, each in a
  tab of its own; with no browser added, the server lists no tools. Needs
  [`agent-browser`](https://github.com/vercel-labs/agent-browser) on your `PATH`.
- **Mods.** Add tabs, inspector sections, commands and themes in TypeScript. Mod tabs can show
  pictures, play video and audio, and sit in a Split beside terminals. See [docs/mods.md](docs/mods.md).

## Supported agents

| Agent | Command | Notes |
|---|---|---|
| Claude Code | `claude` | Required. |
| Codex | `codex` | |
| Antigravity | `agy` | |
| Cursor Agent | `cursor` | |
| Grok | `cursor` | Cursor Agent on a Grok model. Needs a Cursor plan with Grok. |
| OpenCode | `opencode` | Free models, and OpenCode Go's while Go is connected. |
| Kilo | `kilo` | Free models only. |
| Crush | `crush` | OpenRouter free models. |
| Freebuff | `freebuff` | Long-running work only. linkC never routes to it on its own. |
| DeepSeek Harness | `dsh` | OpenRouter free models. Put `OPENROUTER_API_KEY` in `~/.dsh/.env`. |

Turn an agent off in **Settings > Providers**. Pick each agent's model per tier in
**Settings > Models**.

## Requirements

- macOS 14 or later.
- Claude Code (`claude`) on your PATH. linkC does not start without it.
- Optional: any of the other agents above, and Docker for the Tool servers screen.

## Install and run

```sh
./scripts/make-icon.sh                 # once, and when the icon changes
./build-app.sh --install               # build and install to /Applications
open /Applications/linkC.app
~/.local/bin/linkc-mcp --install       # once: add linkC's MCP server to your agents
```

To keep macOS privacy grants across builds, run `scripts/make-signing-identity.sh` once. It makes
a local signing identity that stays on this Mac.

To update, run `./build-app.sh` without `--install`. The sidebar then shows **↓ update**.

## Build and test

```sh
swift build
swift test
./scripts/tsan.sh                              # tests under ThreadSanitizer
./scripts/check-commits.sh origin/main..HEAD   # the commit checks CI runs
```
