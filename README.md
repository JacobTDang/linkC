# linkC

linkC is a macOS menu-bar app for running AI coding agents side by side. It runs Claude Code,
Codex, Antigravity, Cursor Agent, Grok, OpenCode and DeepSeek Harness in one panel, shows at a glance which ones
are working and which need you, and lets them hand tasks and messages to each other.

![Four pixel mascots, one for each agent: Claude Code, Codex, Antigravity and Cursor. They go into the linkC panel. Claude gives a task to Antigravity. Codex reaches its usage limit, and its task moves to Cursor. Then the Board shows a card for an arrow](docs/images/linkc.gif)

A few terms used throughout this README:

- **Agent** — an AI coding CLI: Claude Code, Codex, Antigravity, Cursor Agent, Grok (which runs
  through Cursor Agent), OpenCode (on its free models), or DeepSeek Harness (`dsh`, on OpenRouter's
  free models).
- **Session** — one agent running in a linkC terminal.
- **Terminal** — a plain shell, for a dev server or anything else.
- **Project** — the folder a session or terminal runs in.

## Features

### The panel and sessions

linkC has no Dock icon — click the menu-bar icon to open it. The panel opens in the top-right
corner of whichever display you last used it on, and you can drag its top edge to move it or a
corner to resize it. To open it from the keyboard, pick a shortcut in **Settings > Shortcut**:
⌥ Space, ⌃⌥ Space, ⇧⌘ L or ⌥⌘ C.

The left column groups sessions and terminals by project, one line each: a status glyph under the
project's name, then the title, with no tree lines. A working session's glyph spins and shows no
clock. A session waiting for permission, or whose finished turn you have not seen, shows a coral ◉
and how long it has waited; a ready or finished one you have seen shows how long it has been idle.
**starting**, **ended**, **rate limited** and **error** show a word. A running terminal shows `$`
and its title. A terminal you start an agent in (type `claude`, `codex` or `opencode`) becomes that
agent's session while it runs. It shows as a session row and tab, with the agent's name, and not as a
terminal as well. A Claude there shows whether it works, idles or waits on you, read from the status
Claude Code keeps in `~/.claude/sessions`, and one that waits on you lights its project and joins
**attention**. The linkC MCP can list that session, message it by its session id and turn on Remote
Control in it. It is never given tasks on its own. When the agent exits, it is a terminal again.
Closing the session's row or tab closes the terminal. A collapsed project shows how many rows it hides, or a coral ◉ and a count while
some session in it needs you. Terminals no project owns sit under **terminals**. **attention**
appears only while something needs you: it lists, across every project, the sessions that need you,
then errors, then usage limits; click a row to go to that session. The inspector shows a session's model and what it is doing. At the foot of the column,
**+ new** opens the New session screen and starts an agent: **New session…**, **Continue last…**
and **Resume…** all read the agent's own history, so they find sessions you started outside linkC
too. **≡ menu** opens the screens — Activity, Skills, MCP servers, Tool servers, Terminals and
Settings. **↓ update** appears beside them while a newer build waits. Hover a project and use its
**+** to add another agent, a terminal or an app to it. Right-click a live session and choose
**Hand off to** to pass its work to another agent: pick an agent, then one of its model tiers
(labelled with its configured model) or **Default**. linkC opens a new session in the same folder on
that model, writes a handoff memo to `.linkc/handoffs/<new session id>.md` (goal, the context and
output format its task came with, git status summary and recent terminal output) and types an
opening prompt telling it to read the memo and continue.
The original session keeps running. Sessions and terminals that end are listed under **+ new** >
**Restore earlier**: restore one, restore a session as another agent, forget it, or choose
**Restore all**. Quitting linkC asks first if anything is still running, and quitting stops it.

⌥E hides and shows the left column, as its **«** and the tab row's **»** do, while linkC's panel is key
and a project's tab row is showing; a text field or an app tab's web page keeps the key.

⌥Q dictates into the session or terminal that is showing: press it to start listening and again (or Esc)
to stop. The hint bar shows a live waveform and the words not yet typed. Speech is recognized on this
Mac and never sent off it. Each stretch is typed into the prompt as it settles, at a pause or when you
stop, and Return is never pressed. The first ⌥Q asks for Microphone and Speech Recognition access; if
either is off, the hint bar says where to turn it on (System Settings › Privacy & Security).

![A Claude Code session in its terminal, next to the project sidebar](docs/images/session.png)

The inspector sits beside the terminal. With a session selected it shows that session's status,
model and what it is doing; when its prompt cache goes cold; the
**usage** of every agent that has some to show, the session's own agent first; its **tasks**; and
**in this repo**, the agent cards of every session in that session's repo, its worktrees included, one
line each with what needs you first. Click a row to go to that session.
With no session selected it shows the same usage, and the open tasks across your projects. **▐** at the
right of the hint bar turns the inspector on or off. In a panel too narrow to leave the terminal 80
columns beside it, **▐** opens the inspector over the terminal's right edge instead.

The hint bar along the bottom names what has the keyboard (**TERM**, **PROMPT**, **BOARD** or
**SCREEN**) and lists linkC's shortcuts for it, dropping hints from the right when the panel is
narrow. At its right it counts the sessions that are working and those that need you, and an error
replaces the hints for a few seconds, or until you dismiss it.

### Projects and terminals

Each project has a tab strip: the Board first, then a tab per session and terminal (⌘1 for the
Board, ⌘2–⌘9 for the rest). Open a plain terminal with **New terminal** in the **+** menu.

At the bottom of the center, the prompt bar opens with ⌘K and takes a task typed once. As you type,
it shows the agent, model and effort the router picks for it, and why: the same router as
`linkc_delegate_task` with no `to`, except that for light and standard tasks the bar tries
DeepSeek first (see [DeepSeek Harness](#deepseek-harness-dsh)). Tab moves the pick to the next agent that could take the task
(Shift-Tab to the previous one), Enter opens your own session of it in the project with the task as
its opening prompt, and Esc clears the bar; Esc on an empty bar closes it. If Enter finds the pick
changed, as when OpenCode's or Kilo's own CLI turns its model down and another agent is free,
nothing opens yet: the bar shows the new pick and why, and a second Enter opens it. Start the bar with
`>` to list mod commands instead: type to filter, Tab moves through them and Enter runs one. In an app
tab's web page, ⌘K stays with the page.

A terminal takes its name from its current folder — `~` at home, `Sources` after `cd Sources` —
unless it's running a command like `docker logs`, in which case it keeps that name. An unfiled
terminal follows your `cd`s: it shows under whatever project owns its current folder (a
subfolder doesn't count), and moves if you `cd` elsewhere. Drag a terminal onto a project to file
it there permanently — a filed terminal stays put regardless of where you `cd`. Drag it onto the
**Terminals** label, or use **Move out of** in its context menu, to unfile it. linkC remembers
each terminal's folder, so restarting one reopens it there. A terminal that exits stays in the
sidebar, output and all, until you dismiss it.

Drag a terminal from the sidebar onto another terminal to show them together in the project's Split
tab, up to eight at a time. Drag a pane's title row to move it within the split. Where you drop decides the layout: dropping on a pane's left or right edge puts the
new terminal beside that pane, and dropping on its top or bottom edge puts it above or below. Each
drop splits only the pane you dropped on, so you can build any arrangement, such as one large pane
on top with two under it. Drag the gap between two panes to resize them, or double-click it to make
them the same size again. When a pane closes, its neighbours take its space and the other panes keep
their sizes.

Live sessions and terminals draw in SF Mono. When a Nerd Font is installed (a "… Nerd Font" or
"… NF" family), the icons that prompts and tools draw with it (folders, file types, the git branch)
come from that font, and only the icons do; without one they draw as boxes, as they still do in the
Terminals screen's previews. linkC picks the font up at launch, so a Nerd Font installed later shows
after a restart.

### The Board

Each project has a Board: a diagram of the system that you and your agents build together, kept
in `system-map.json` at the project root.

![The Board, showing linkC's architecture as components, frames and labeled arrows, next to the project sidebar](docs/images/board.png)

The tools are **Select** (V), **Component**, **Arrow** (A), **Frame** (F), **Note** (N) and
**Text** (T), plus **Tidy up** to lay out the whole diagram again along its flow. Components come in
three groups:

- **System** — database, table, cache, queue, storage, service, host, external.
- **AI agents** — agent, model, tool, MCP server, router, start, end, vector store, memory,
  prompt, state, human.
- **Hardware** — ALU, MUX, DEMUX, register, RAM, control unit, adder, decoder, clock, bus.

Arrows can be plain, conditional, control or bus; a bus arrow can carry a bit width, shown after
its label (`rs1 data  32`). Hover a component or arrow for a details card — an arrow's two ends,
label and width or style; a component's kind, description, and its inbound (**IN**) and outbound
(**OUT**) arrows. Click to pin it instead: the inspector opens on the right with the same
details, and **Edit…** (or a double-click) opens the editor.

Three lenses make dense boards easier to read: **All**, **Data** (plain and bus arrows at full
strength) and **Control** (control and conditional arrows at full strength) — linkC remembers
each Board's lens. **◎ Focus** narrows the view to the pinned item, its neighbors, and the arrows
between them; Esc leaves Focus, Esc again closes the inspector. A component can carry the logo of
its technology — PostgreSQL, Redis, Docker, and others.

Any component can have its own **detail board** for what's inside it: click **↳ Go deeper** in
the inspector or context menu, and linkC creates one if it doesn't exist yet (marked with **↳**
once it does). Detail boards live in `system-map.<slug>.json` next to `system-map.json`, and can
nest further. On a detail board, the parent component's neighbors appear as faint **ghosts** at
the edges — you can draw arrows to them but not move or edit them, and a ghost gets a ⚠ (never a
deletion) if its parent-board connection disappears. The breadcrumb at top left shows where you
are; click a segment, or press ⌘↑, to go up. The **Boards** menu lists every board in the
project, each with its own remembered position, zoom and lens.

A **table** component renders a database table's columns, with a key mark for primary and
foreign keys and a line from each foreign key to what it references. Pin a table to edit its
columns in the inspector — each edit is one undo step. The **Schema** menu imports and exports
Postgres SQL:

- **Import SQL file…** reads `CREATE TABLE` and `ALTER TABLE` statements and updates the Board.
  Tables or columns that only exist on the Board are kept and marked planned; nothing is ever
  deleted, and skipped statements are reported.
- **Import from Supabase** runs `supabase db dump` in the project folder, through your login
  shell — linkC never holds database credentials.
- **Copy SQL** and **Export SQL…** write `CREATE TABLE` statements in foreign-key order. linkC
  never runs SQL against a database.

Agents read and edit the Board through the linkC MCP server; linkC lays out the diagram again
after each edit.

### Agents that work together

linkC ships an MCP server, `linkc-mcp`, registered as `linkc-multiplier`. Its tools let agents
hand off work and share context with each other:

| Tool | Purpose |
|---|---|
| `linkc_delegate_task` | Give a task to another agent, with an optional model tier or one of the agent's listed models, optional reasoning effort, and optional verification. Omit `to` (or pass `auto`) to let linkC pick the agent, tier and effort from the prompt and live limits. With `project`, the task goes to an agent in another project. `prompt` is the request stated as an action; optional `context` holds the background the worker cannot see and optional `output_format` what the sender needs back, each at most 8,000 characters. linkC pastes them into the worker in tagged blocks beside its own rules. |
| `linkc_handoff` | Hand off the calling session to another agent, with an optional model tier, specific model, or explicit goal. linkC opens the new session in a window of its own, writes the memo to `.linkc/handoffs/<new session id>.md` and types an opening prompt to continue. |
| `linkc_remote_control` | Turn on Claude Code's Remote Control in every Claude Code session linkC runs, and in a Claude you started in one of its terminals, so you can drive them from claude.ai or the Claude app on another device. Each session is named `<project> · <session title>`, as in the panel. |
| `linkc_ask` | Ask an agent in another project a question, with the same optional `context` and `output_format`. The answer, at most 1,000 characters, comes back to the session that asked. |
| `linkc_list_projects` | List the other projects linkC knows, with each open session's agent and whether it is idle or busy. Under each project, one line per session gives its id, title and state, and says when you started its agent in a terminal. Your own project's sessions are listed last. |
| `linkc_start_task` | Accept a task that linkC delivered. |
| `linkc_complete_task` | Report a task as done or failed. With `close_session`, also ask linkC to close the reporting worker. |
| `linkc_cancel_task` | Cancel a task. |
| `linkc_close_worker` | Close the worker that carried a task you delegated. |
| `linkc_get_task` | Show the full record of a task. |
| `linkc_my_tasks` | List your open tasks. |
| `linkc_send_message` | Send a message to another agent. With `session`, it goes to exactly that session, by the id `linkc_list_projects` shows: the only way to reach a terminal you started an agent in. It cannot be combined with `task_id` or `reply_to`, and `to` and `project`, when given, must be the session's own. The receiver is told the sender's id and answers with `session` too. With `task_id`, it goes to the worker holding that task. With `project`, it goes to an open session in another project; `reply_to` answers a message that came from another project. Optional `context` holds the background the reader cannot see and optional `output_format` what the sender needs back; to another project each is at most 2,000 characters, as `message` is. linkC pastes them in tagged blocks beside the message. |
| `linkc_get_inbox` | Show the queued messages and the active agent limits. |
| `linkc_post_note` | Post a note that all agents in the project can read. |
| `linkc_broadcast_intent` | Tell the other agents your goal and your files. |
| `linkc_check_conflicts` | Find out if another agent claims a file. |
| `linkc_get_project_context` | Show the Board, and the goals and notes of the other agents. With `project`, read another project's: its notes are listed by title, and `note` reads one in full. |
| `linkc_get_board`, `linkc_edit_board` | Read or edit the Board, or a detail board. The `detail` step creates a component's detail board; the `column` step adds, changes or removes a table column. `linkc_get_board` with `project` reads another project's Board. |
| `linkc_get_models`, `linkc_switch_model` | List the models each agent offers (with the tier using each, agy's quota pool and the active limits), or change one. With `task_id`, `linkc_switch_model` changes the worker holding that task. |
| `linkc_mod_post` | Send `data` (any JSON, at most 64 KB) and optionally an `image` (a PNG or JPEG, at most 8 MB) a `video` (an MP4, MOV or M4V, at most 64 MB) and an `audio` (an MP3, WAV, M4A, AAC or FLAC, at most 64 MB) to a [mod](#mods) the owner has, such as a progress tab, by its `mod` name. linkC looks among the calling project's mods first, then the owner's own. The mod must be running and declare the `data` permission; otherwise the call fails and says why. linkC copies the files and keeps the newest 50 posts of each mod. |
| `linkc_get_usage_status` | Show the usage each agent has left. |
| `linkc_code_graph` | Ask a local graph of the project's code where something is defined, what calls it, how two parts connect, or what a change affects. Listed only while **Settings > Code graph (Graphify)** is on and Graphify is installed. |

`linkc_remote_control` types `/remote-control <project> · <session title>` into each running Claude Code session
once it is idle, and accepts the first-run "Enable Remote Control" dialog for you. It reaches only the Claude Code
sessions linkC runs in its own terminals, not Claude Code started anywhere else. The tool returns one line per
session. A session still busy when the call returns is listed as in progress; a failure is in the result, or a
notification if it comes after.

linkC delivers tasks and messages by typing them into the receiving agent's terminal — every
message queued for one agent goes in as a single paste. A task can carry a model tier (light,
standard or deep), configured per agent in **Settings > Models**, or a single model from that
agent's list. Each tier also has a reasoning effort (defaults: light → low, standard → medium,
deep → high). Claude gets `--effort`; Codex gets `-c model_reasoning_effort=…`; Crush gets
`reasoning_effort` on the pinned models in its per-session config. Antigravity keeps effort in its
model ids (`gemini-4-hydrogen-low`, `-medium`, `-high`), so it gets `--effort` only for a level
`agy models` lists for the tier's model; any other model, such as its Claude ones, runs as
configured, and Settings offers only the levels the model lists. Cursor Agent / Grok bake effort
into model ids and cannot be pinned by linkC; OpenCode and Kilo's TUIs have no effort flag —
Settings says so beside those agents. A task may name an effort too; one the agent or model cannot
take is refused when the task is delegated. When `linkc_delegate_task` omits `to` (or passes
`auto`), a pure router picks the agent, tier and effort from the prompt's whole words and phrases
(a short trivial edit → light; web research or browsing → a browse-capable agent, preferring agy,
light when the prompt is short; ordinary work → standard; an architecture change, hard debugging, a security
review, a database migration → deep), never picks Cursor (it takes no tier), skips limited agents
and pools, prefers usage headroom, ties to an agent already open in the folder, and says why it
passed over the others. A verified task also carries a test command: linkC runs it itself, and the
work only counts as done if the tests fail before it and pass after.

**Settings > Providers** turns an agent off. linkC then never routes, delegates or hands off work to
it, does not run its CLI, and leaves it out of every menu; a task already queued for it fails and says
so. Sessions already open keep running. Grok is turned off on its own, though it runs on Cursor's CLI.

linkC reads each agent's models from its own CLI (`agy models`, `cursor-agent models`,
`opencode models`, `kilo models`, `crush models`) at launch, every 6 hours, when Settings opens and
when you press Refresh under **Settings > Models**. OpenCode is listed again when the integrations
`opencode auth list` shows change (checked every 5 minutes), so connecting OpenCode Go brings in its
models. Claude and Codex, which have
no list command, use a short list of checked ids. Each tier in **Settings > Models** picks from that
list, or takes a typed id under "Other…". OpenCode is limited to its free models: `-free` models of
any provider (`opencode/…-free`, `opencode-go/…-free`), Big Pickle and local Ollama models; any
other OpenCode model, including OpenCode Go's paid ones, is refused wherever it is set or launched.
While OpenCode Go is connected, a tier set to `opencode/<name>` runs on `opencode-go/<name>` when Go
lists that free model, since Go's free models are capped apart from the anonymous free tier. OpenCode's
anonymous free tier, OpenCode Go and Ollama are separate quota pools: when OpenCode shows its free
cap ("Free usage limit reached", "You've used today's free messages"), linkC records a limit on that
pool only and tells the delegating agent which model hit it and which free OpenCode models are still
usable. OpenCode's Continue and restore reopen the session's own conversation (or, for Continue,
the folder's newest one no session has open) only if it last ran on a free model; otherwise they
start a new conversation on the free default model and say why. Kilo and Crush follow the same free-only rule with their own free models,
and linkC pins each of their sessions to the chosen free model, so a model picked earlier in the
CLI itself cannot take over. Freebuff is for long-running work only (deep research, large
implementations, reverse engineering), since a short session costs the same as a long one: linkC
never sends it a task on its own, and only an agent that asks for it gets it. A model that does not exist, is not free, is rate-limited or is rejected
at launch is reported to the delegating agent at once, with the reason and what is not limited.

When no agent of the right kind is free, linkC launches one to carry the task, so several workers of
one agent can run side by side: three tasks for Codex with no Codex free start three Codex workers.
A free agent is one that is idle or still starting and is not holding a task it has not reported. Each worker closes
once it has been idle for a minute since its task ended, unless another task for the same kind of
agent is waiting for it, and after ten idle minutes at the latest. The delegating agent can close it
sooner with `linkc_close_worker`, and the worker can close itself when it reports with
`close_session`. linkC closes a worker only when it is idle, holds no other open task, and waits on
none it delegated. Sessions you start yourself never close by themselves, a worker becomes yours
only when you type or paste into it (opening, clicking or scrolling it does not), and the session
selected in the panel is never closed.

An agent you start yourself, typed into a linkC shell terminal or running in another terminal app,
can delegate too: linkC serves every folder where its MCP server runs, not only the folders of its
own sessions. A Claude started outside linkC in Desktop, Documents or Downloads can make macOS ask
once whether linkC may access that protected folder, since linkC then watches it.

An agent in one project can reach another project that linkC knows: one in the sidebar, or one
where an agent's MCP server runs. `linkc_list_projects` lists them, and the tools above take the
other project's folder name or full path as `project`. An ask or a task is written into that
project's own inbox and runs there like any of its tasks, starting a worker if none is free. Its
answer or report comes back to the session that sent it, so the reading happens in the other
project and only a short answer reaches the asker. Cross-project messages are at most 2,000
characters, a back-and-forth stops after 10 replies, and the other project's Board and notes can be
read but not changed.

### Code graph

`linkc_code_graph` answers "where is this defined", "what calls it", "how do these two connect" and
"what does a change affect" from a graph of the project's code, so an agent reads the files the graph
names instead of searching for them. In a small test it cut uncached input tokens by about a quarter on
code-exploration questions.

It is off by default. linkC does not install Graphify: run `uv tool install "graphifyy[mcp]"`, then turn on
**Settings > Code graph (Graphify)**, which says whether it found `graphify` (in your `PATH`, `~/.local/bin`,
`/opt/homebrew/bin` or `/usr/local/bin`). Without it, agents are not offered the tool. Graphify reads the code
with tree-sitter on your Mac: no API key, and nothing leaves it.

Graphs are kept in `~/Library/Caches/linkC/graphs/`, one folder per project folder (each worktree has its
own), and nothing is written into the repository. A graph is built by a background process at a low
priority, so a call never holds the session up for a whole build. With no graph yet, a call waits for the
build up to 20 seconds, then says the graph is still being built and the agent searches meanwhile. A graph
that is behind the commit or working tree answers at once, its first line saying it is being rebuilt. The
working tree counts only files Graphify reads: code files, package manifests (`pyproject.toml`, `Cargo.toml`,
`go.mod`, `pom.xml`), and scripts that start with `#!`. Graphify reads `.github/` and `.claude/` too, so they
count; `.git`, `.build`, `.omc`, `.superpowers`, `.claude/worktrees` and the files git ignores do not.
A build that fails is reported as an error with Graphify's own output, or, when a graph that is behind can
still answer, in the answer's first line. No other build starts for the same commit and working tree for 60
seconds. The project must be in a git repository. An answer is cut at 12,000 characters, with a last line
saying how much was left out, and `budget` is 1 to 8000 tokens. Every answer starts with the commit the graph
covers, whether it includes uncommitted changes, and how old it is: edits made after that are not in it, and
it can miss some callers, so confirm with a search before changing a signature. Graphs of project folders
that no longer exist are deleted when a new build starts.

### Opening an agent from a terminal

`linkc <agent> "prompt"` (installed by `build-app.sh` at `~/.local/bin/linkc`) opens claude, codex,
agy, cursor, grok, opencode or crush in a new linkC window, in the folder you ran it from, with the prompt
typed in. Exiting the agent closes the window. `--tier light|standard|deep` picks the model tier.
An agent can add `--task` to hand the prompt off as a task: the new session is a worker it can
follow with `linkc_get_task` and close with `linkc_close_worker`. A task worker opens in the panel,
under its project, like a delegated worker, not in a window of its own. `--context TEXT` and
`--output-format TEXT`, valid with `--task`, give the task the same background and wanted output
as the tool's fields. If linkC isn't running, the command starts it.
The task is recorded in the folder you run the command from, so an agent hands work off from the
folder it started in: that is the folder its `linkc_get_task` reads.

When an agent hits its usage limit, its current task moves to another available agent — never
back to the one that gave it — and the limited agent rests until it actually recovers. The agent that
gave the task is told in a line linkC types into its terminal, naming the agent that took the work on,
and the limited worker closes by itself once it holds no task, so it does not sit open at its limit
banner. A task that names a model is never moved: it stays with its worker until the limit ends. linkC
prefers real evidence over a guess: an already-known reset time from the agent's own usage
window, or a time the limit message itself states ("try again at 3:05 PM", "in 2h 10m"), and
only falls back to a fixed cooldown when neither is available. Separately, linkC watches for a
task that stalls: no start after 10 minutes, a question left unanswered for 5 minutes, or no
screen change for 15 minutes. When one of those trips, linkC tells both you and the agent that
handed off the task.

### DeepSeek Harness (dsh)

DeepSeek Harness is [dsh](https://www.npmjs.com/package/@deepseek-ai/dsh), DeepSeek's coding agent.
linkC runs it on OpenRouter's free models: `nvidia/nemotron-3.5-super-vl:free` for the light and
standard tiers, and no model for deep until you set one under **Settings > Models**. Only `:free`
ids are accepted, wherever they are set.

Set it up once: install dsh, then put your OpenRouter key in `~/.dsh/.env`.

```sh
npm i -g @deepseek-ai/dsh
```

```sh
OPENROUTER_API_KEY=<your OpenRouter key>
```

linkC never edits `~/.dsh` and never holds the key: dsh reads `OPENROUTER_API_KEY` itself. Each
run gets a temporary overlay (`dsh --patch`) that picks the free model and, in a linkC session,
adds linkC's tools; the overlay is deleted when the session ends. Your own dsh setup is untouched.

dsh ships no terminal interface, so a DeepSeek terminal runs a small chat that linkC provides,
`linkc dsh [--resume <session id>] [--model <id>] [--prompt <text>]`. It runs
`dsh --profile headless --json` once per message, with the message on standard input and the
session carried on from one message to the next, and prints the answer, a line for each tool call
and a token count. Ctrl-C stops the run that is live and returns to the prompt; Ctrl-D exits.
Pasting works, so a delegated task or the prompt bar's opening prompt arrives as one message.
Continue and restore reopen the session with `--resume`.

linkC reads the screen by the chat's fixed lines. A marker begins at column 0; the answer, the tool
lines and the step lines are printed two spaces in, so nothing the model writes can pass for one:

| Line | Meaning |
|---|---|
| `dsh> ` | The chat is idle and waiting for a message. |
| `dsh working… (Ctrl-C stops the run)` | A run is live, until the next `dsh> `. |
| `dsh session <id>` | The dsh session's id, printed once. |
| `dsh stopped` | Ctrl-C stopped the run. |
| `dsh error <CODE>: <message>` | The run failed. `RATE_LIMIT`, `QUOTA` and `ACCOUNT_QUOTA` count as a usage limit, and linkC routes around DeepSeek for the usual cooldown. `AUTH` and `MISSING_CREDENTIAL` say to check `OPENROUTER_API_KEY` in `~/.dsh/.env`. |

The prompt bar tries DeepSeek first for light and standard tasks, when `dsh` is installed, on in
**Settings > Providers**, not limited and given a free model for the tier. Deep tasks, and tasks
delegated by an agent with `linkc_delegate_task`, are routed as before.

### Discord

linkC can post its events to a Discord channel, so you can follow your agents from your phone:
- an agent finishing, needing permission or input, or ending with an error;
- a task delivered, done, failed, expired or cancelled;
- a worker closing;
- rate limits.

In Settings > Discord, paste a channel's webhook URL (Discord: channel settings > Integrations > Webhooks)
as the default. A project can have its own webhook: its events, and those of its subfolders and worktrees, go
there instead and never to the default.
Name the webhook "linkC" in Discord: its posts show that name. Webhook URLs are kept in your Keychain. linkC
only posts; nothing in Discord reaches your agents. Each event is a small card, green when something finished,
yellow when an agent needs you, red when something failed; information posts silently. Posts are paced to
Discord's limits, and a burst of events arrives as one digest. A webhook that Discord reports as deleted stops
posting, and linkC tells you so.

### Usage and limits

The inspector shows what each agent has left, including its 5-hour and 7-day windows where the agent
reports one: its **usage** block covers each agent that has something to show, with the selected
session's agent first. linkC reads Claude Code's 5-hour and 7-day limits from the status line it adds to
each Claude Code session, and Codex usage from session files under `~/.codex/sessions` — none of it
leaves your machine. If you have a status line of your own, linkC runs it behind its own: yours still
shows, and linkC reads the usage it reports. Every five minutes while the panel is open, linkC also asks
two agents what they have used, and shows the answer unless the agent is turned off: Antigravity's
5-hour and weekly quota from `agy usage --json` (with more than one quota group, each window is tagged
with its group, as `gemini 5h`), and the free-model requests for the day on the OpenRouter key dsh
uses, from OpenRouter. For that last one linkC reads `OPENROUTER_API_KEY` from `~/.dsh/.env` at each poll
and sends it, as a bearer token, only to `https://openrouter.ai/api/v1/key`; it keeps the numbers and not the key.
A read that fails shows as an error line with the reason. Cursor Agent, Grok and OpenCode give linkC no
quota to show (OpenCode's free models publish none), so linkC can only show a limit for them once the
limit message actually appears in the terminal. An agent with nothing to show has no row.
Antigravity's quota comes in two pools, Gemini and Claude/GPT, and linkC limits only the pool that
ran out: with the Gemini pool spent, agy can still run Claude Opus or Sonnet. Your own agy sessions
open on agy's default tier model so linkC knows which pool they draw on.

### App tabs

A project can open a local web app as a tab, added from the **Apps** section of its **+** menu;
it appears in the tab strip after sessions and terminals. linkC starts the app's server when you
open the tab and stops it — along with every process it spawned — when you close the tab or quit
linkC. It never starts an app on its own: after a restart, an app tab reads **Not running** until
you click **Start**, and if linkC stopped unexpectedly, the next launch stops whatever apps were
still running. A tab that fails to start shows the reason and the app's last output lines.
**Settings > Apps** adds apps available to every project.

### Mods

The guide, the `$` API reference and two example mods are in [docs/mods.md](docs/mods.md). `linkc mod new <name> [--repo]` starts a mod and `linkc mod check [path]` checks one without opening linkC.

A linkC mod is a folder with a `mod.json` and an `index.ts` that adds to linkC. So far the mod system has
the runtime, with commands, events and storage; the UI: tabs, inspector and sidebar sections and bottom-bar
widgets, drawn from elements; read-only file access; and the agent bridge: data that agents post to a mod,
and the sessions a mod can see and message; and themes. The rest of the
[design](docs/superpowers/specs/2026-12-06-linkc-mods-design.md) comes in later phases.

- **Where they live.** User mods go in `~/Library/Application Support/linkC/mods/<name>/` and run
  everywhere. A project can ship its own in `.linkc/mods/<name>/`: those run only for that project, and
  only after you trust them in a prompt that lists what the mod can do. linkC asks again whenever the
  mod's code changes: a changed `mod.json` or any `.ts` file in its folder, which covers a new version or a
  changed permission list. Hidden files and folders (names that start with `.`) and `node_modules` are not
  code: they are not checked, and a mod cannot import them. linkC reads a mod's code once and runs what it
  read, so what you are asked about is what runs, even for a file a mod imports later. An answer saved
  before linkC began to check the code counts as not asked. User mods are yours and are not asked about.
- **What a mod can do.** `register($)` receives `$`. `$.toast` shows a message in the hint bar, `$.sound` plays a macOS system sound, `$.store`
  keeps JSON per mod, `$.events.on` hears `session.started`, `session.working`, `session.idle`,
  `session.waiting`, `session.ended`, `limit.hit`, `limit.cleared` and `project.selected`, and
  `$.command.add` adds a command to the prompt bar (type `>` in it) with an optional shortcut. A
  permission in `mod.json` gates each of them.
- **Agent data.** A mod with `data` receives what agents send it with `linkc_mod_post` (see
  [Agents that work together](#agents-that-work-together)). `$.data.on(fn)` calls `fn` once with each new
  post, oldest first, as `{ data, image?, video?, audio?, from: { agent, sessionId? }, at }`; posts that were already there when
  the mod started are not replayed. `$.data.latest()` is the newest post or `null`, so a mod that starts again
  can draw at once. `image` is a path an `Image` element can show, `video` one a `Video` element can and `audio` one an
  `Audio` element can: linkC copied the file into the mod's own post folder, and an `Image`, `Video` or `Audio` may name that folder as well as what
  `$.fs` reaches. A handler is held to the
  same time limit and failure rules as an event handler. A post linkC cannot read is logged, shown as a
  message and skipped. A repo mod takes posts only from agents in its own project; a user mod from any.
  Posts live in `~/Library/Application Support/linkC/mod-posts/`.
- **Sessions.** `$.session.list()` (permission `sessions`) returns `{ id, agent, title, project, state, since }`
  for each session, where `state` is `working`, `waiting`, `idle` or `ended` and `since` is an ISO time.
  `$.session.send(id, text)` (permission `sessions:send`, a separate grant) sends `text`, at most 4,000
  characters, to that session as a note from the mod, which linkC delivers as it does a message from an
  agent (`[Peer Note from mod <name>]`); an unknown or ended session is an error. A repo mod sees and reaches only the sessions of its own project, a user mod
  every one.
- **Surfaces.** A mod draws with `$.tab.add(id, title, render)` (a tab beside "board"; permission `tab`),
  `$.inspector.section(id, title, render)` (below the built-in inspector sections; `inspector`),
  `$.sidebar.section(id, title, render)` (under the selected project's rows; `sidebar`) and
  `$.bar.widget(id, render)` (one line in the bottom bar, left of the working count, in a slot of its own at most 40 characters wide that cuts a longer line with `…`; `bar`). A user mod
  shows for every project, a repo mod only while its own project is selected. `render` is a pure
  function that returns an array of elements; linkC calls it when the mod loads, and again after
  `$.ui.refresh()` or a `$.store.set`. There is no polling, and a render may not call either of them.
- **Elements.** `$.ui.Text`, `Meter`, `List`, `Image`, `Video`, `Audio`, `Markdown`, `Row`, `Column`, `Button` and `Divider`
  each take an object of the fields in the design (`$.ui.Meter({ label: "run", value: 0.4 })`; a `Button`
  and a list item take `onClick`). linkC draws them in its own monospace style: there is no field for a
  font, a frame or a size, and a field an element does not have is an error. A render that returns
  anything else, a bad field, a meter outside 0 to 1, more than 1000 elements or a tree nested more than
  12 deep turns the mod off. A builder reports a mistake at the line that made it; a bottom-bar widget may
  hold only `Text`, `Meter`, `Button` and `Row` of those. An `Image`, `Video` or `Audio` path is held to the same scope as
  `$.fs`, and for a mod with `data` also its own post folder. A `Video` (MP4, MOV or M4V, at most 256 MB) plays
  muted and looping from the file; a click pauses it, and `[🔇 sound off]` under it turns its sound on. An `Audio` (MP3, WAV, M4A, AAC or FLAC, at most
  256 MB) is a one-line player that plays only when clicked. One sound plays at a time across linkC, an `Audio` or a video with its sound on.
- **Files.** `$.fs.read(path)`, `$.fs.list(path)` and `$.fs.watch(path, fn)` need `fs:read`. A repo mod
  sees only its own project and a user mod only its own folder; a path that leaves it by `..`, an
  absolute path or a link is an error, not an empty answer. A read is at most 2 MB of UTF-8 text.
  `$.fs.list` returns `{ name, isDirectory, size }` for each entry, and `$.fs.watch` watches a folder.
- **Themes.** `$.theme.define({ name, palette, glyphs? })` (permission `theme`) adds a theme to
  **Settings > Theme**, where one is chosen at a time; "linkC" is the built-in one. `palette` needs all twelve
  colors, each `"#rrggbb"`: `background`, `raised`, `hover`, `hairline`, `textPrimary`, `textSecondary`,
  `textTertiary`, `focus`, `attention`, `working`, `success` and `error`. `glyphs` may replace `working`,
  `idle`, `needsYou` and `shell`, each with one narrow character (an emoji is wide, so it is refused). A mod
  may define at most 16 themes, each name once.
  Only user mods may define themes: a repo mod that asks for `theme` fails to load. The board's colors, the
  note colors and each agent's color are not themed, and nor are a terminal's text colors, so a light
  background suits terminals poorly. A light background does turn the windows' title bars and controls
  light. The choice is kept; when the mod that defines it is off or has failed, linkC draws its own colors
  and Settings says so. Saving the mod recolors linkC at once.
- **TypeScript.** Types are stripped on load. A mod can import only relative `.ts` files inside its own
  folder, none of them hidden or in `node_modules`; a link in the folder that leads out of it fails the
  mod, whichever file it is, `mod.json` and `index.ts` included. A mod's code is read once when it loads,
  at most 16 MB a file and 64 MB in all; a file that changes later is not run until the mod reloads. A
  mod's `version` must look like `1.2.3`.
- **Its words.** A `$.toast` message always starts with `mod <name>:`, is cut to one line, and a mod may
  show three in ten seconds (the rest go to the log). `$.store.set` takes at most 256 KB per key and 1 MB
  per mod. Events reach a mod one at a time, after the change that caused them has finished.
- **Hot reload.** Saving `mod.json` or a `.ts` file in a mod's folder reloads that mod: its `unregister`
  runs, everything it registered is dropped, and `register` runs again.
- **Failing loud.** A mod that throws, fails to load, or runs for more than 250 ms in one call turns off,
  shows `mod <name>: <message> (<file>:<line>)` as a message (for a cut-off, where the script had got to),
  logs it, and keeps the error in **Settings > Mods**, where each mod also has a switch and a declined
  repo mod a **Trust** button. If linkC cannot read its saved answers about mods, no mod runs until you set
  them aside there; they are kept, not overwritten. A broken `mod.json` in a repo mod you have not trusted
  is listed and logged, but never shown as a message.

### Notifications

The menu-bar icon turns coral when a session is done or needs input. linkC sends a macOS
notification only for a session you're not already watching — meaning the panel is open, linkC
is active, and that session's tab is selected. Click a notification to jump to its session.

### Other screens

The sidebar's **≡ menu** opens these:

- **Activity** — a timeline of agent events, with a summary per agent.
- **Skills** — the skills installed for your agents.
- **MCP servers** — your agents' global and project MCP servers, with connection status.

  ![The MCP Servers screen, with global and project MCP servers and their status](docs/images/mcp-servers.png)

- **Tool servers** — your Docker containers and Compose projects: start, stop, restart, and open
  their logs in a terminal.
- **Terminals** — your plain shells, running or exited, with a preview of each.
- **Mods** — the mods linkC found, with their state, last error and permissions, and a switch for each.
- **Settings** — launch at login, the shared browser, the keyboard shortcut, which agents are on,
  per-tier models and effort, apps, and Discord webhooks.

## Supported agents

| Agent | Command | How linkC knows the session state |
|---|---|---|
| Claude Code | `claude` | Hooks push each event to a local HTTP server inside linkC. |
| Codex | `codex` | linkC reads the terminal screen every second while the panel is open or work is in flight, every five seconds otherwise. |
| Antigravity | `agy` | linkC reads the terminal screen every second while the panel is open or work is in flight, every five seconds otherwise. |
| Cursor Agent | `cursor` | linkC reads the terminal screen every second while the panel is open or work is in flight, every five seconds otherwise. |
| Grok | `cursor` | Cursor Agent on a Grok 4.7 model, in its own settings folder (`~/.cursor-grok`). linkC reads the terminal screen as it does for Cursor Agent. |
| OpenCode | `opencode` | OpenCode on one of its free models, picked per tier in Settings > Models. linkC reads the terminal screen as it does for Codex. |
| Freebuff | `freebuff` | Freebuff on its own default model (DeepSeek V4.1 Flash), within its free daily hours. For long-running work only: linkC never routes a task to it on its own, and it takes no tier or model. |
| Kilo | `kilo` | Kilo on one of its free models (`:free`, `-free`, or a `/free` router), pinned per session. Free models need no Kilo login. |
| Crush | `crush` | Crush on OpenRouter's free models (`openrouter/…:free`) for both its large and small model, pinned per session. Needs your free OpenRouter key in Crush. |
| DeepSeek Harness | `dsh` | dsh on OpenRouter's free models (`…:free`), through linkC's own chat (`linkc dsh`). linkC reads the chat's fixed `dsh>`, `dsh working…` and `dsh error` lines. Needs your free OpenRouter key in `~/.dsh/.env`; see [DeepSeek Harness](#deepseek-harness-dsh). |

## Requirements

- macOS 14 or later.
- Claude Code, with `claude` on your PATH — linkC won't start without it.
- Optional: Codex (`codex`), Antigravity (`agy`), Cursor Agent (`cursor`), OpenCode
  (`opencode`) and DeepSeek Harness (`dsh`). linkC can only start an agent whose command is installed. Grok needs Cursor Agent
  and a Cursor plan that includes Grok 4.7; it uses Cursor's existing login. OpenCode's free models
  need no account.
- Optional: Docker for the **Tool servers** screen.

## Install and run

1. Render the app icon — once, and again whenever you change it:

   ```sh
   ./scripts/make-icon.sh
   ```

2. Quit linkC if it's running, then build and install it:

   ```sh
   ./build-app.sh --install
   ```

3. Start it:

   ```sh
   open /Applications/linkC.app
   ```

4. Register the MCP server with your agents, once:

   ```sh
   ~/.local/bin/linkc-mcp --install
   ```

   This adds `linkc-multiplier` to the MCP configuration of Claude Code, Codex, Antigravity, Cursor Agent
   and OpenCode.

5. Allow the notification permission when macOS asks for it.

linkC ships one Claude Code mod, [`inline-images`](mods/inline-images), which draws pictures in the
chat. It is inside the app, and on launch linkC installs it to
`~/Library/Application Support/linkC/mods/inline-images`. Claude Code loads no mod from linkC unless
you ask: to load it in every session, add that folder to `env.CLAUDE_CODE_PLUGIN_DIRS` in
`~/.claude/settings.json` (separate several plugin folders with `:`).

linkC's terminals tell Claude Code they can draw pictures (`CLAUDE_CODE_FORCE_TERMINAL_IMAGES=1`):
SwiftTerm speaks the kitty graphics protocol, but Claude Code only draws pictures in a terminal
that names itself kitty, Ghostty or iTerm2.

### Updating a running copy

Run `./build-app.sh` without `--install` to build `dist.noindex/linkC.app` only. Once that build
is newer than the running app, the sidebar's foot shows **↓ update** — click it to install
and restart linkC, then restart your sessions from **+ new** > **Restore earlier**.

### Signing

macOS ties privacy grants such as Screen Recording and notifications to the app's signature. An
ad-hoc signature changes with every build, so each update would ask for them again. To keep them,
`build-app.sh` and the in-app update sign with a local identity named "linkC Local Signing" when
the login keychain has one. Run `scripts/make-signing-identity.sh` once to create it. It is a
self-signed certificate that stays on this Mac. Without it, both sign ad-hoc: `build-app.sh` warns,
and the in-app update says so at the next launch if it replaced a build signed with the identity.
Each in-app update logs what it did to `~/Library/Logs/linkC-update.log`.

Either way `open` works on the Mac that built the app. On any other Mac, Gatekeeper blocks the
first launch — right-click the app and choose **Open** instead.

## Build an app for linkC

An app for linkC is any local web app: linkC starts its server and shows its page in a tab.

1. Serve the app's UI as a web page from a local HTTP server.
2. Add `.linkc/app.json` to the app's root folder:

   ```json
   {
     "name": "Circuit MCP",
     "start": ["uv", "run", "python", "run_ui.py", "--port", "{port}"],
     "health": "/api/status"
   }
   ```

| Field | Required | Contents |
|---|---|---|
| `name` | Yes | The tab and menu-item name. |
| `start` | Yes | The command and arguments, run in the app's root folder through your login shell. linkC replaces each `{port}` with a free port. |
| `health` | Yes | A path starting with `/` that returns 2xx once the app is ready. |
| `path` | No | The page linkC opens. Defaults to `/`. |
| `env` | No | Environment variables for the app. |
| `port` | No | A preferred port, 1024–65535, used when free — this keeps the page on the same origin, and its local storage, across restarts. |

The server itself must:

- Listen only on `127.0.0.1`, on the port linkC gives it (also passed as `LINKC_PORT`).
- Return 2xx from `health` within 60 seconds of starting.
- Stop within 5 seconds of SIGTERM — after that, linkC SIGKILLs every process the app started.
- Write logs to stdout and stderr.
- Keep its data on disk; linkC stops the app whenever you close its tab.

linkC keeps its own data in the project's `.linkc` folder. If your repo ignores `.linkc/`, narrow
that to `.linkc/*` and add `!.linkc/app.json`.

Optional: the page URL includes `linkc=1`, so an app can hide its own header when running inside
linkC and use a dark background instead.

## Build and test

```sh
swift build                                    # compile
swift test                                     # run the unit and integration tests
./scripts/tsan.sh                              # run the tests under ThreadSanitizer
./scripts/check-commits.sh origin/main..HEAD   # check commit messages and whitespace, as CI does
```

## Source layout

| Folder | Contents |
|---|---|
| `Sources/LinkCKit/App` | The coordinator: sessions, the relay that delivers tasks and messages, the watchdog and updates. |
| `Sources/LinkCKit/Apps` | App tabs: the app manifest, the app catalog, the app process and the record of running apps. |
| `Sources/LinkCKit/Blackboard` | The shared state of a project: the inbox, tasks, messages, notes and handoffs. |
| `Sources/LinkCKit/Board` | The Board model: edits, merges, layout, arrow routing, component kinds and logos. |
| `Sources/LinkCKit/Config` | Integrations: Docker, MCP server health and skills. |
| `Sources/LinkCKit/Dsh` | DeepSeek Harness: the `linkc dsh` chat, its event renderer, marker lines and overlay, and the session-id files. |
| `Sources/LinkCKit/Discord` | Discord: events, webhook URLs in the Keychain, the paced queue and the message cards. |
| `Sources/LinkCKit/Core` | Domain models, agent kinds, model tiers, the session store and project grouping. |
| `Sources/LinkCKit/Git` | The Git commands for verified tasks. |
| `Sources/LinkCKit/Hooks` | Claude Code hooks: the event decoder, the local HTTP server and the settings composer. |
| `Sources/LinkCKit/MCP` | The MCP protocol, the `linkc-multiplier` tools and their registration. |
| `Sources/LinkCKit/Mods` | linkC mods: the host, loader, manifest, trust store, event mapping and the vendored TypeScript transform. |
| `Sources/LinkCKit/Notify` | The focus rule and the notification delivery. |
| `Sources/LinkCKit/Preferences` | App preferences, the panel display choice and the sidebar state. |
| `Sources/LinkCKit/Shell` | The shell's logic: which columns fit, key hints, the attention list, the inspector's content and the status glyphs. |
| `Sources/LinkCKit/Terminal` | Embedded terminals, dev shells and process inspection. |
| `Sources/LinkCKit/Usage` | The usage readers for each agent, and the usage formats. |
| `Sources/LinkCKit/Verification` | The test runner for verified tasks. |
| `Sources/linkc` | The menu-bar app: the status item, the panel, the sidebar and the keyboard shortcut. |
| `Sources/linkc/Board` | The Board canvas, its tools and the project tab strip. |
| `Sources/linkc/Shell` | The shell's views: the sidebar and tab rows, the inspector and the hint bar. |
| `Sources/linkc/TUI` | The shared terminal-style pieces: section headers, meters, key hints and the spinner. |
| `Sources/linkc/Screens` | The Activity, Skills, MCP servers, Tool servers, Mods, Terminals and Settings screens. |
| `Sources/linkc-mcp` | The `linkc-mcp` executable. |
| `Tests/LinkCKitTests` | The unit and integration tests. |
| `scripts` | The app icon renderer, the agent skill sync script and the ThreadSanitizer script. |
