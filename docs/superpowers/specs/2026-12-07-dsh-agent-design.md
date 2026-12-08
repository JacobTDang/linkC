# DeepSeek Harness (dsh) as a linkC agent, on OpenRouter's free Nemotron

**Date:** 2026-12-07
**Status:** Approved by the owner in conversation (shape: worker + chat tab; the prompt bar picks dsh first; install dsh)

## 1. Problem

Jacob wants DeepSeek Harness as a linkC agent, and wants the prompt bar ("describe a task — linkC picks the agent") to run its tasks on `nvidia/nemotron-3.5-super-vl:free` through dsh, on OpenRouter, instead of Claude Sonnet.

dsh 0.2.2-rc.5 is installed (`npm i -g @deepseek-ai/dsh`, `/opt/homebrew/bin/dsh`). Facts checked on this machine, 2026-12-07:

- **No terminal UI ships.** The shipped profiles are `headless` and `web`. `dsh tui` fails: `profile "tui" does not exist`.
- **One-shot runs:** `dsh --profile headless [--patch <file>] [--json] [--session-id <id>] "<task>"`, or `-` to read the task from stdin. `--patch` is a launcher flag and goes before the app's own flags (`--json`, `--session-id`); after them dsh answers `{"type":"error","message":"unknown option '--patch'"}` and exits 1. Answer on stdout, diagnostics on stderr. Exit 0 on success, 1 on error.
- **`--json` events**, one per line:
  ```
  {"type":"session","sessionId":"session-…","cwd":"…"}
  {"type":"status","phase":"turn_start","turn":1}
  {"type":"status","phase":"step_start","turn":1,"step":1}
  {"type":"text","text":"pong"}
  {"type":"status","phase":"step_end","turn":1,"step":1,"usage":{"inputTokens":…,"outputTokens":…,"totalTokens":…}}
  {"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"completed"}}
  {"type":"final","sessionId":"session-…","reason":{"kind":"completed"},"text":"pong"}
  ```
  An error ends the turn with `"reason":{"kind":"error","error":{"message":"…","code":"NO_ADAPTER" | "MISSING_CREDENTIAL" | …}}`, the same in `final`, a `dsh: <CODE>: <message>` line on stderr, and exit 1.
- **Resume:** `--session-id <id from the session event>` continues the same session (the turn number goes on). An unknown id is an error.
- **No `--model` flag.** The model comes from the profile tree. `--patch <file>` adds an overlay after the user's layers, so linkC passes its own overlay per run:
  ```yaml
  - id: llm-pi-ai
    config:
      providers:
        openrouter:
          api: openai-completions
          baseURL: https://openrouter.ai/api/v1
          apiKeyEnv: OPENROUTER_API_KEY
          models:
            - id: "nvidia/nemotron-3.5-super-vl:free"
              input: [text, image]
  - id: agent-default-model
    config:
      provider: openrouter
      model: "nvidia/nemotron-3.5-super-vl:free"
  ```
  This replaces the provider list for linkC's runs only. The user's own dsh setup (Ollama default, their MCP servers in `~/.dsh/cordis.patch.yml`) is never edited.
- **Credentials:** the key is `OPENROUTER_API_KEY`, held by dsh (its credentials service or `~/.dsh/.env`), never by linkC. Without it the run fails with `MISSING_CREDENTIAL`.
- **Still unknown, to capture once the key is set:** the exact error for OpenRouter's free-tier cap (HTTP 429) and for a daily free-model quota, and what a tool-permission request looks like under `--approval-policy ask`.

## 2. Goals

- **A full linkC agent**, as OpenCode, Kilo and Crush are (specs 2026-11-07-opencode-agent, 2026-11-12-freebuff-kilo-crush): its own `AgentKind` (`dsh`, shown as "DeepSeek"), pill, colour and logo, New menu entry, Continue and restore, delegation, linkC's MCP tools, limits.
- **Chat tab.** A dsh session is a normal linkC terminal running a small REPL that linkC ships, `linkc dsh` (in `linkc-cli`):
  - It prints a prompt line, reads a line (bracketed paste included, so linkC's paste-and-submit delivery works), and runs `dsh --profile headless --patch <linkC overlay> --json --session-id <id> -` with the text on stdin.
  - It renders the events as plain text: the answer text, one short line per step (`· step 2`), and a usage line at the end of a turn.
  - Then it prints the prompt again. The first run has no `--session-id`; the id from its `session` event is kept for every later run.
  - Fixed, documented markers for linkC's screen reader: the idle prompt, a working line while a run is live, and `dsh error <CODE>: <message>` on an error. A marker begins at column 0 and every screen and limit rule anchors there; the renderer indents the model's text, the tool lines and the step lines by two spaces and strips control characters from them, so model output cannot fake a marker.
  - `linkc dsh --resume <session-id>` continues a session. `linkc dsh --model <id>` picks the overlay's model. `linkc dsh --prompt <text>` runs a first task right away, for delegated workers.
  - Ctrl-C while a run is live stops that run (SIGINT to the child), not the REPL. Ctrl-D at the prompt exits.
- **State** comes from those markers (`LimitDetector`/screen rules, as for the other agents). Working while a run is live, idle at the prompt, a limit when the error is a rate limit or quota.
- **Models and the free rule.** dsh offers OpenRouter `:free` models only. Seeded tiers: light and standard `nvidia/nemotron-3.5-super-vl:free`, deep empty (unconfigured, so delegation refuses it loudly). Editable in Settings like the other agents.
- **MCP.** linkC's MCP server reaches dsh through the same per-run overlay: an `insert` of `@deepseek-ai/dsh-mcp-client` with `transport: stdio`, the `linkc-mcp` command, and the session's `LINKC_SESSION` / `LINKC_AGENT` in `env`. Nothing is written to the user's dsh files.
- **Prompt bar picks dsh first.** For light and standard tasks typed in the prompt bar, dsh comes first in the routing order when installed and not limited. Otherwise routing goes on as today. Deep tasks route as today. `linkc_delegate_task`'s auto-route is unchanged.

## 3. Non-goals

- Paid OpenRouter models, the `dsh web` UI, the community dsh-tui, DeepSeek's own account login.
- Editing `~/.dsh` files from linkC.
- Holding the OpenRouter key.

## 4. Integration points

Follow the OpenCode/Crush integration point by point (see spec 2026-11-12-freebuff-kilo-crush §4 for the list: `AgentKind` and its descriptor, `AgentLogo`, `Theme`, the New menu, `RelaunchPlan`, `ProcessSnooper`, `TerminalPreview`, `LimitDetector`, `UsageRows`, `MCPRegistrar` (dsh: no file, overlay only), `MCPServer`, `LinkCCommand`, `BoardTech`, Settings, the model lists).

- **Executable.** The agent's command is the bundled `linkc-cli dsh …`, which needs `dsh` on PATH. "Installed" means `dsh` resolves.
- **Model list.** No CLI listing: the list is the overlay's provider models (OpenRouter `:free` ids), seeded with the Nemotron id.
- **Session id.** The REPL writes the dsh session id where linkC reads it for Continue/restore (as OpenCode's id is learned), and prints it once at start.

## 5. Testing

- The REPL's event renderer and marker lines: unit tests over the captured JSON lines in §1, committed as fixtures under `Tests/LinkCKitTests/Fixtures/dsh/`.
- The REPL loop: a test runs it against a fake `dsh` script that replays fixture events, checking the argv (`--session-id` from the second run on, `--patch`, stdin), the prompt and working markers, Ctrl-C handling, and an error run.
- The overlay: generated YAML for a model and an MCP session env, checked against the shape above.
- Screen states and limits from the markers, including an error line.
- Router: the prompt bar puts dsh first for light and standard, not for deep, and skips it when limited or not installed. The MCP auto-route order is unchanged.
- One real capture with the key set: a working run, a resume, and the free-tier limit, if it can be reached cheaply. Commit the captures as fixtures.
