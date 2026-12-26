# linkC

linkC is a macOS menu-bar app that runs your AI coding agents side by side. It shows which agents
work and which need you. The agents can hand tasks and messages to each other.

![The linkC panel with the inspector on the right: projects and their sessions, one needing attention, on the left; a Claude Code session at work in the middle; usage meters and tasks on the right](docs/images/panel.png)

*Shown with the inspector on the right. By default it sits under the projects.*

## Features

### The panel

- **Every agent in one place.** Click the menu-bar icon, or set a shortcut in Settings. Projects are on
  the left, the open tab is in the middle, and mods draw in a canvas on the right.
- **Status at a glance.** Each session is one line under its project, and a session in a git worktree sits
  under its repo. A coral ◉ means it needs you, and **attention** lists everything that does. Hover a session
  for its age and subagents.

  <img src="docs/images/left-column.png" width="240" alt="The left column: projects in bold, each with its sessions, two git worktrees one step in under their repo, and usage above the footer">
- **Alerts.** An agent that finishes or needs you slides in as a card at the top right; click it to open the
  session. With the panel hidden it is a macOS notification. Neither makes a sound.

  <img src="docs/images/corner-alerts.png" width="330" alt="Two cards under the system bar: Claude finished, and Codex is rate limited until 5:00 PM">
- **Usage meters.** Each agent's 5-hour and weekly windows. A figure turns amber near the limit. An agent
  at its limit shows a red `limit` and when linkC retries it.
- **System bar.** A line along the top shows the Mac's processor, memory and network, whether Claude's API
  answers, and what linkC and everything it started take.
  ![The top of the panel: processor use with a block per core, memory, network speed, the API's answer time, and linkC's own share](docs/images/system-bar.png)
- **Layout.** Settings > Layout orders and hides the sections under the projects, moves them to the right,
  or turns the system bar off. Drag the edge of the left column or the mod canvas to resize it, and
  double-click it for its usual width.

### Sessions

- **Prompt bar.** Press ⌘K and type a task. linkC picks an agent and model, says why, and opens a
  session. If the project has a session labelled orchestrator (right-click it), the text goes there
  instead; Tab switches to a new session.
  ![The ⌘K prompt bar under a session: a typed task, and the agent, model and reason linkC picked for it](docs/images/prompt-bar.png)
- **Groups.** Drag a terminal onto another to show up to eight together, or right-click a tab or a sidebar
  row and choose Open Beside. Terminals, mod tabs, apps and the browser can stand side by side. Their tabs stand
  together in a box: click one to go to its pane, or right-click it to show it alone, take it out or ungroup them all.
  Drag the line at a pane's right side to size that pane; the others keep their width. Double-click it to even them out.
  When they do not all fit, the row scrolls: swipe sideways over any of them, or click or drag the bar under them.
  Drag a tab out of the panel to give it its own window.
  ![A group that scrolls sideways: its tabs in one box, a session and a mod tab in full, one more pane cut off at each side, and the bar under them](docs/images/split-scroll.png)
  ![A group of four terminals, their tabs in one box: Claude Code, Codex, a second Claude Code waiting on a question, and a dev server](docs/images/split.png)
- **Restart.** Right-click a session to restart its agent on the same conversation, so new settings,
  plugins or a CLI update reach it. Codex, Antigravity, Cursor, Grok and Freebuff reopen their newest
  conversation in the folder. Kilo and Crush can't restart.
- **Your messages.** The ticks at the left edge of a full-screen Claude Code session are the messages you sent.
  Point at one to read it and its answer, click it to go there, or step with ▴ and ▾.
- **Auto-accept.** Right-click a project to have linkC say yes to the permission prompts of the Claude Code
  sessions it started there and in that repo's git worktrees, and to `/cd` into a new folder. A delete is accepted
  when linkC can tell every path and all are in the project or a temporary folder; other deletes, questions and
  plans are still yours, and so is a folder outside your auto-accept projects whose settings run commands.
- **Hand off.** Right-click a session to continue its work on another agent.
- **Restore.** Ended sessions and terminals are under **+ new** > **Restore earlier**.
- **Dictation.** Press ⌥Q and speak into the session's prompt. Speech stays on this Mac.

### Agents working together

- **Delegation.** Through linkC's MCP server, agents give each other tasks, send messages and ask
  questions across projects. A task can run in its own git worktree. When an agent hits its limit, its
  task moves to another agent.
- **Managers.** An orchestrator can hand a large piece of work to a manager: a session of its own that splits
  it, starts workers and sends back one report, so the details stay out of the orchestrator's context. Rows
  are tagged `orch`, `mgr` or `worker`. Right-click a session to label it yourself.
  ![A project with an orchestrator, the manager it started and that manager's worker, each with its tag](docs/images/roles.png)
- **No lost tasks.** A worker that stops without reporting is reminded once. If it stops again, the
  agent that gave it the task is told, with the commits made since.
- **File notices.** When a Claude Code session edits a file another one has read, linkC tells the other.
  It sees only sessions linkC starts, and not edits made by shell commands or other agents.
- **Board.** A diagram of the project's system, kept in `system-map.json`, that you and your agents edit
  together. Add it from `+`.

### Tools and add-ons

- **Tool servers.** Settings > Servers lists the MCP servers you set up for every project, with how many copies
  run in linkC's Claude sessions and their memory. Switch one off for new sessions, close the running copies, or
  have each server start only when a session first calls it.
- **Browser.** `+` > Browser runs one headless Chrome for the repository. Every agent can use it, and you
  can watch and take over. Needs [`agent-browser`](https://github.com/vercel-labs/agent-browser) on your
  `PATH`.
- **App tabs.** Open a local web app as a tab. Add `.linkc/app.json` to its folder with a `name`, a
  `start` command (use `{port}`) and a `health` path.
- **Mods.** Add tabs, sections, commands and themes in TypeScript. See [docs/mods.md](docs/mods.md).
- **Discord.** Post agent events to a channel (Settings > Discord).

### Keys

| Key | Does |
|---|---|
| ⌘K | Open the prompt bar |
| ⌘1–⌘9 | Go to a tab |
| ⌥S | Go to the next session that needs you |
| ⌥A / ⌥D | Go back / forward, from pane to pane in a group too |
| ⌥Q | Start or stop dictation |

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

## Command line

`build-app.sh` links `linkc` into `~/.local/bin`.

```sh
linkc codex "fix the login test"      # open an agent on a prompt, in this folder
linkc exclusive -- swift test         # wait until no other heavy run holds this repository
linkc mod new my-mod                  # start a mod
```

## Build and test

```sh
swift build
swift test
./scripts/tsan.sh                              # tests under ThreadSanitizer
./scripts/check-commits.sh origin/main..HEAD   # the commit checks CI runs
```
