# Browser tab, linkc-browser server, Board in the + menu

Two pull requests. Part 1 (Board) ships first. Parts 2–4 (Browser) ship together.

## 1. Board in the + menu (PR 1)

Today `ProjectTabs.tabs` puts a Board tab first in every project.

- The Board tab shows only when the project's "board added" flag is set. The flag is kept per canonical project path in `AppPreferences`. It starts off for every project, also for a project that has a saved board.
- The strip's `+` menu gets `Board`, after the terminal items. It sets the flag, shows the tab and selects it. The saved board opens as it is today. The item is hidden while the tab shows.
- The Board tab gets a close button. Closing it clears the flag. The board file stays on disk.
- ⌘1–⌘9 pick the tabs in strip order, whatever the first one is. With no tabs, ⌘1 does nothing.
- ⌥A / ⌥D skip history entries for a board that is no longer shown.
- `ProjectTabs.tab(forDigit:)`, `cycle(from:)` and their doc comments stop saying the Board is first. An unknown current tab counts as the first tab.
- The README's Tabs line says the Board is added from `+`.

## 2. A browser per repository, added from the + menu (PR 2)

`SharedBrowser` already runs one headless Chrome per repository and closes the tabs of a session that ends. It keeps doing that. What changes is when it starts and how agents reach it.

- The `+` menu gets `Browser`. It sets the repository's "browser added" flag in `AppPreferences`, starts the repository's Chrome, writes the browser file (below), and opens the Browser tab.
- The flag belongs to the repository, so the Browser tab shows in every linkC project inside it.
- The flag is kept. At launch, linkC starts Chrome for each repository whose flag is set when one of its projects is first shown.
- When `agent-browser` cannot be found on the login-shell `PATH`, the item is disabled and says `agent-browser not found`. Nothing starts.
- Closing the Browser tab stops Chrome, removes the browser file and clears the flag. When any agent session still has a tab open in it, linkC asks first: `Close the browser? <n> agents are using it.`
- **Browser file.** `~/Library/Application Support/linkC/browsers/<sha256 of the repository root, hex>.json` holds `{ "root": <path>, "port": <Chrome's DevTools port> }`. linkC writes it when Chrome answers on its port and removes it when Chrome stops. At launch, linkC removes every browser file whose port does not answer `/json/version`.
- **Removed.** The launch-time lease (`SharedBrowserLease`, its three environment variables and `TerminalSession.scrubbedEnvironment`'s handling of them), the wait for Chrome before a session starts (`browserStarts` in `AppCoordinator`), reading agent-browser out of each agent's config (`AgentBrowserServer.swift`, `AgentDescriptor.browserDelivery`), and the `sharedBrowserEnabled` setting and its Settings row. Agents reach the browser one way only: the server in part 3.

## 3. The linkc-browser MCP server (PR 2)

- `linkc-mcp --browser` runs it. It is the same binary, so nothing new is installed.
- `MCPRegistrar.registerAll` registers it as `linkc-browser` in every config it registers `linkc-multiplier` in, the same way. dsh gets it in linkC's per-run overlay, beside `linkc-multiplier`.
- **Finding its browser.** The server takes the repository root of its working folder (`git rev-parse --show-toplevel`, or the folder itself outside a repository), hashes it as above, and watches that browser file. It needs no linkC session id, so it works for every agent, also Cursor, Grok and Freebuff, whose servers get no linkC variables.
- **No browser file.** `initialize` declares `tools: { listChanged: true }`. `tools/list` returns no tools. A `tools/call` returns an error: `No browser in this project. Add one from + → Browser in linkC.`
- **Browser file appears.** The server starts `agent-browser mcp --tools core` with `AGENT_BROWSER_CDP=<port>`, `AGENT_BROWSER_PIN_TAB=1` and `AGENT_BROWSER_SESSION=<name>`, and completes the MCP handshake with it. `<name>` is `linkc-<LINKC_SESSION>` when that variable is set, otherwise `linkc-<pid>`. The server then forwards `tools/list` and `tools/call` to it unchanged and sends `notifications/tools/list_changed` to the agent.
- **Browser file goes away, or its port changes.** The server stops its agent-browser process, sends `notifications/tools/list_changed`, and is back to "no browser file" (or starts again on the new port).
- **agent-browser exits on its own.** The next `tools/call` returns an error that names its exit code and the last lines of its stderr. The server starts it again on the call after that. Nothing is retried silently.
- **The agent closes the server (EOF).** The server closes its own pinned tab (`agent-browser --session <name> close`, then `Target.closeTarget` on the tab's id through the DevTools port), then exits. linkC's existing sweep closes any tab left over from a session that ended.
- The README gets a Browser line: `+` → Browser, what agents see, and that `agent-browser` must be installed.
- The user removes their own `agent-browser` entry from `~/.claude.json`. linkC does not edit it.

## 4. The Browser tab (PR 2)

- A new `ProjectTab.Kind.browser`. It is in `splittableIDs` and can be torn off into its own window. There is at most one per project.
- **Connection.** One DevTools WebSocket per Browser tab, on Network.framework (not `URLSessionWebSocketTask`, see `DevToolsSocket`). It stays open while the tab shows. It closes when the tab is hidden, closed or torn back.
- **Picker.** Above the page: one entry per page target in the repository's Chrome. Each entry shows the title of the linkC session that owns it (`linkc-<session id>` maps to a session), or `(unknown)` for a page no session owns. It also shows the page's title. A new page an agent opens is selected when nothing was shown.
- **Frames.** `Page.startScreencast` (JPEG, at most the pane's size in pixels) on the selected target. Each frame is acknowledged with `Page.screencastFrameAck`. The frame is drawn scaled to fit, centred, never stretched. The page's own viewport is never changed.
- **Take over.**
  - Mouse moves, clicks, drags and the scroll wheel in the frame are mapped from pane points to page CSS pixels and sent with `Input.dispatchMouseEvent`.
  - Keys go through `Input.dispatchKeyEvent`, and text through `Input.insertText`, while the Browser tab has focus.
  - The bar above the page has `←`, `→`, `⟳`, and a URL field that sends `Page.navigate` on Return.
  - While the user's input is the most recent input to the page (cleared 3 s after the last event), the bar shows `driving`.
- **Errors.** When the socket drops, or Chrome stops, the pane shows the reason and a `reconnect` button. It does not show a stale frame as live.

## Testing

Tests first, through seams. The CI machines have no agent CLIs and no Chrome.

- `ProjectTabs.tabs` with the board flag off and on, ⌘-digit and cycling with no Board tab.
- The linkc-browser server's states, run against a fake browser file and a fake agent-browser process: no file, file appears, file goes away, port changes, the child exits, EOF closes the tab.
- `tools/list_changed` is sent once per change, never at start.
- Pane-to-page coordinate mapping (letterboxing, Retina scale).
- Matching page targets to sessions by agent-browser session name.
- Before the PR: one live run with a real headless Chrome and the real `agent-browser mcp`, using the exact command line linkC runs, driven by a Claude Code session in a linkC project. It also checks that removing the change makes the run fail.

## Out of scope

A visible (headed) Chrome window, more than one browser per repository, recording, and the `network`, `state` and `debug` tool profiles.
