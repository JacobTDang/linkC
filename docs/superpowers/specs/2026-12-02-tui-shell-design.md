# TUI shell: design system and main shell (UI redo, part 1)

Date: 2026-12-02. Branch `ui/tui-shell`.

## Goal

Redo linkC's look toward a monospace terminal UI in the style of herdr and OpenCode: a solid dark
surface, text instead of chrome, status shown by glyphs and color, and a key-hint bar. The redo is in
three parts, each with its own spec, plan and pull request:

1. **Design system and main shell** (this spec): tokens, panel surface, left column, center (tabs,
   header, prompt, terminal), inspector, hint bar, narrow-panel layout, Cloud removal.
2. Screens: Settings, Skills, MCP servers, Tool servers, Activity, Terminals, New session.
3. Board canvas, split panes and torn-off window chrome.

Until parts 2 and 3 land, those surfaces sit in the new shell on the solid background with their
current look.

## Decisions

| Question | Decision |
|---|---|
| Layout | herdr's three columns: left tree, center tabs and terminal, right inspector, bottom hint bar |
| Surface | Solid near-black, no glass |
| Accent | Periwinkle for UI; coral only for "needs you" |
| Session rows | Two lines: title, then a dim `model · latest activity` line |
| Hint bar | Names what has focus and lists linkC's real shortcuts; no new modal mode; Esc stays with the agent |
| Inspector | Shows the selection: a session's status, context, usage, tasks and its repo's sessions; with no session, usage for every agent and open tasks |
| Servers and Cloud | Cloud UI and its polling are removed. Docker stays in the Tool servers screen only |
| linkc-agents mod | Unchanged |
| Approach | Tokens first, then each shell view rebuilt in place; old code deleted as each view is replaced |

## 1. Visual language

Every color, size and glyph below lives in `Theme` (colors, type) and a LinkCKit `TUIGlyph` table
(glyphs, status mapping). No view sets a literal font or color.

**Surface.**
- Panel background `#0B0B0C`, opaque.
- One raised step, `#161618`, for blocks: the prompt, the selected row, the selected tab.
- Dividers are 1pt hairlines, `#1F1F22`.
- Corners are square everywhere. No radius, shadow, blur or gradient.

**Type.** SF Mono (`Font.system(.monospaced)`) only.
- Body 12pt; dim qualifiers 11pt.
- Hierarchy comes from tone and weight (regular, semibold), not size.
- Tones: primary `#E4E4E6`, secondary `#9A9AA0`, dim `#5C5C63`.

**Color, only where state needs it.**

| Role | Color | Used for |
|---|---|---|
| UI accent | periwinkle `#7C9CF5` | selected tab underline, focused block's left edge, meters, mode badge, `+ new`, `↓ update` |
| Needs you | coral `#D97757` | `◉`, "needs you", attention counts |
| Working | amber `#E5A84B` | `●` working, spinner, context near auto-compact |
| OK / running | green `#5EB59C` | `●` live terminal |
| Error | red `#D9534F` | `×`, error text |

**Status glyphs.**

| Session state | Glyph | Color |
|---|---|---|
| needs you | `◉` | coral |
| working | `●` | amber |
| idle | `○` | dim |
| starting | `◌` | dim |
| usage limit | `⊘` | amber |
| error, exited with failure | `×` | red |
| plain terminal | `$` | secondary; then green `●` running, red `× code` failed, dim `exited` |

- Tree lines: `├ └ │`.
- Disclosure: `▾ ▸`.
- Spinner: braille `⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏`.
- Meters: cell-aligned blocks, `█` filled in the accent, `░` track in dim. A meter is a whole
  number of character cells wide.

**Agents by name.** The shell draws no agent logos or brand colors. A session reads as
`claude · opus` in plain text, so status is the only color in the tree. The Board's own logos are
untouched.

**Motion.** Views swap instantly. Hover shows the raised step. The spinner is the only animation,
and it stops under Reduce Motion (shows `●`). The shimmer and the activity icons go: an activity line
is plain dim text.

## 2. Layout

```
linkC                 «│»  board  ◉ claude  agy  $ june  +              linkC · opus │ ◉ Cursor cont…  needs you
projects        4 live │                         2 subagents ▾  142k · $1.87       │ linkC · claude · opus
▾ linkC            ◉ 1 │                                                           │
  ├ ◉ Cursor cont…  2m │   (agent terminal)                                        │ context
  │   opus · Review…   │                                                           │ ██░░░░░░ 20%  ◷ 3m
  └ $ june           ● │                                                           │
attention     priority │                                                           │ usage · claude
◉ Cursor cont… · linkC │ ▌ write the docs page too                                 │ 5h     ████░░░░ 38% 4h
▸ earlier           11 │ ▌ agy · gemini-4 · standard   cheapest agent with room    │ weekly █░░░░░░░ 12% 6d
+ new  ↓ update ≡ menu │                                                           │
───────────────────────┴───────────────────────────────────────────────────────────┴──────────────────────────
 TERM  ⌘K prompt  ⌘1-9 tabs  ⌃Tab next tab                         ⠋ 2 working · ◉ 1 needs you  ▐
```

**Columns by panel width.** The panel keeps its saved size and never resizes itself. A LinkCKit
`ShellLayout.columns(width:cellWidth:)` decides what shows:

| Panel width | Shows |
|---|---|
| ≥ left (240) + 80 terminal columns + inspector (240) | all three columns |
| ≥ 600 and below that | left and center; `▐` opens the inspector as an overlay on the center's right edge |
| < 600 | left or center, swapped with `«` / `»` (today's breakpoint behavior) |

The user's `«` collapse and `▐` toggle are remembered and win over width, except that the inspector
never shows beside the terminal when that would leave the terminal under 80 columns; it overlays
instead. The overlay is the inspector view on the panel background with a hairline left edge; `▐`, a
click outside, or opening a row closes it. Esc stays with the agent. The left column folds only while the
tab row (and its `»`) is showing: on a screen or the launcher the tree stays.

## 3. Left column (240pt)

```
linkC                    «
projects           4 live
▾ linkC               ◉ 1
  ├ ◉ Cursor continuation   2m
  │   opus · Reviewing PR #107
  ├ ● agy                working
  │   gemini · Run swift test
  └ $ june                    ●
▸ ml-snake
terminals
  └ $ projects              ●

attention          priority
◉ Cursor continuation · linkC
⊘ cursor · rars-mcp  retry 2h
× codex · circuit_mcp

▸ earlier                11
─────────────────────────
+ new          ↓ update  ≡ menu
```

- **Header:** `linkC` and `«` (collapse).
- **projects:** the qualifier on the right counts live sessions. A project row shows `▾/▸`, its name,
  and a coral `◉ n` when n of its sessions need you (nothing otherwise).
- **Session rows** have two lines:
  - Line 1: tree line, status glyph, title, and on the right the state word or age.
  - Line 2, dim, indented under the title: `model · latest activity`, from the existing activity label.
    Line 2 is omitted when the session has neither a model nor activity.
- **Terminal rows** are one line: `$`, name, and on the right a green `●` while running, a red
  `× code` after a failed exit, or a dim `exited`. linkC does not know a terminal's ports, so none show.
- **terminals:** unfiled terminals, as today.
- **attention:** a flat list across all projects of sessions that need you, then errors, then usage
  limits, each ordered by how long it has waited. A row reads `glyph title · project`, with a limit's
  retry time on the right. Clicking a row focuses its session. The header always shows; when the list
  is empty it reads `all quiet` in dim, so the column does not jump.
- **earlier:** collapsed by default, with its count. Rows restore on click, as today.
- **Footer:**
  - `+ new` opens the New session screen.
  - `↓ update` appears in the accent only when a build is waiting, and installs it.
  - `≡ menu` opens a menu of the screens: Activity, Skills, MCP servers, Tool servers, Terminals,
    Settings, then `Quit linkC` under a divider. These replace today's nav rows.
- **Selection:** the selected row gets the raised step and a 2pt periwinkle left edge. Hover gets the
  raised step only.
- **Unchanged behavior:** drag a terminal onto a project to file it, drag onto `terminals` to unfile
  it, context menus (Hand off to, Move out of, Dismiss…), Earlier restore, ⌘1–9.
- **Leaves the column:** the Usage section and the usage footer (to the inspector), Servers, Cloud.

## 4. Center

```
»  board  ◉ claude  agy  $ june  +                  linkC · opus
   ──────                             2 subagents ▾  142k · $1.87
   (agent terminal)

▌ write the docs page too, and link it from @README.md
▌ agy · gemini-4 · standard   cheapest agent with room
```

- **Tab row.**
  - Tabs are text: `board`, then sessions and terminals named the way the tree names them, then `+`.
  - The selected tab has the raised step, primary text and a 2pt periwinkle underline; the others
    are secondary.
  - A tab shows a status glyph only for needs you (`◉`), error (`×`) or working (`●`).
  - `×` close shows on hover.
  - Tear-off drag, ⌘1–9 and the tab context menu are unchanged.
  - `»` at the far left shows only while the left column is collapsed.
- **Session header,** merged into the tab row's right side (replaces `SessionHeaderStrip`):
  - Line 1, dim: `project · model` (a shell shows `project · folder`). linkC does not know an agent's
    permission mode, so none shows.
  - Line 2: the subagents chip (`n subagents ▾`, same popover) and the session's tokens and spend
    (`selectedUsageLabel`).
  - The 2pt context hairline is replaced by the inspector's context meter.
  - The collision banner stays as a full-width strip under the tab row when it fires, drawn as a red
    `×` line.
- **Prompt bar (⌘K),** OpenCode style, at the bottom of the center while open:
  - A raised-step block with a 2pt periwinkle left edge.
  - Line 1 is the input.
  - Line 2, dim, is the router's pick (`agent · model · effort`) and its reason.
  - Tab, Shift-Tab, Enter, Esc and the second-Enter-on-a-changed-pick rule work as today.
- **Terminal:** SwiftTerm's background becomes `#0B0B0C` with a 12pt inset. Its ANSI palette and font
  are unchanged.
- Board, Split and app tabs keep their current content (restyled in part 3).

## 5. Inspector (240pt)

**With a session selected:**

```
◉ Cursor continuation  needs you
linkC · claude · opus
~/Projects/linkC

context
██░░░░░░  20%
◷ cold in 3m

usage · claude
5h      ████░░░░  38%  4h
weekly  █░░░░░░░  12%  6d

tasks 2
● write the tests     → agy
× document it

in this repo  3
◉ Cursor continuation   2m
● agy · gemini     working
○ codex · gpt-5       idle
```

- **Header:** glyph, title, state; then `project · agent · model`; then the folder. No permission mode
  or git branch: linkC has neither without new polling.
- **context:** the context meter (from `contextFill`), amber above 75% as today's hairline is; the
  cache clock beneath, from the session's card. Hidden for an agent that reports no context.
- **usage · agent:** one meter per plan window of the session's agent, with reset time. A stale
  reading dims. An agent with no data shows `— no usage data` and the reason on hover.
- **tasks:** linkC tasks this session holds or delegated, with state glyph and the other party. Hidden
  when there are none.
- **in this repo:** the `AgentsColumn` cards as one-line rows, needs-you first, the selected session
  included. Clicking a row focuses it (the existing `openAgentCard` rules).

**With no session selected** (Board, launcher, a screen):
- **usage:** one row per agent with its tightest window as a meter, or `⊘ limit · retry …`, or
  `— no usage data`.
- **tasks n open:** open tasks across projects, `glyph title  project → worker`. Clicking a row focuses
  the worker's session.

The inspector builds from data linkC already has (`AgentCard`, usage rows, the task board) and adds no
polling. A LinkCKit `InspectorContent.build(...)` produces its sections so the choice of sections is
tested without views.

**Torn-off session windows** show the same inspector beside their terminal, under the same 80-column
rule.

The per-agent "show agents column" preference becomes one `showsInspector` preference. The old
per-agent values are not migrated; the inspector starts on.

## 6. Hint bar

```
 TERM  ⌘K prompt  ⌘1-9 tabs  ⌃Tab next tab                         ⠋ 2 working · ◉ 1 needs you  ▐
```

- **Badge:** what has focus: `TERM` (a terminal), `PROMPT` (the ⌘K bar), `BOARD` (a Board tab), or
  `SCREEN` (a screen). Periwinkle block, dark text.
- **Hints:** linkC's shortcuts for that context, from one LinkCKit `KeyHints.for(_ context:)` table:
  - `TERM`: `⌘K prompt`, `⌘1-9 tabs`, `⌃Tab next tab`.
  - `SCREEN`: none. Those keys are off while a screen is open: the tab strip's key monitor stops and
    `⌘K` returns early.
  - `PROMPT`: `enter open`, `tab next agent`, `⇧tab previous`, `esc clear`.
  - `BOARD`: the Board's tool and edit keys.
  A test feeds every hint's key through `TabKeyMap` or `BoardKeyMap` and requires a command back, so a
  hint can't name a shortcut linkC doesn't handle. Hints drop from the right when the bar is too
  narrow. Esc is listed only under `PROMPT`, where linkC owns it; elsewhere it belongs to the agent.
- **Right side:** spinner and `n working` while any session works, `◉ n needs you` when any does, then
  `▐`, which toggles the inspector.
- **Errors:** while `lastError` is set, it replaces the hints as a red `× message` with a dismiss `×`;
  it shows for a few seconds, or until `×`.
  The panel no longer uses `ErrorBar`; the screens keep it, as one red `× message` line, until part 2.

## 7. Removed

- The glass `NSVisualEffectView` behind the panel and torn-off windows; both become opaque `#0B0B0C`.
  The panel window keeps a 10pt corner radius as its window shape; everything inside is square.
- The card treatment in the shell. `PlaneCard` and `cardSurface` stay, repainted as the flat square
  raised step, because the screens (part 2) still use them; part 2 removes them.
- Agent logos (`AgentLogoView`) in the shell. The view is deleted if nothing else uses it.
- `SessionHeaderStrip` and `ShellHeaderStrip` (merged into the tab row).
- `AgentsColumnView`, `AgentsColumnHost`, the column's popover fallback, and the per-agent
  agents-column preference. The LinkCKit `AgentsColumn` model stays; the inspector uses it.
- The sidebar's Usage, Servers and Cloud sections, its nav rows, and `SidebarFooter`'s usage label,
  with the "usage footer" setting.
- `ErrorBar` in the panel. The screens keep a one-line form of it until part 2.
- **Cloud:** `CloudSection` and its rows, `OracleService`, `SupabaseService`, `HealthMonitor`,
  `WatchedEndpointsStore` and the watch list, their tests, their polling in `AppModel`, and Settings'
  Watched services section. `SupabaseSchemaDump` stays (the Board's Import from Supabase uses it).
- README sections that describe removed UI are updated.

## 8. Testing

Test-driven: each LinkCKit unit below gets failing tests before its code.

| Unit | Tested behavior |
|---|---|
| `TUIGlyph` | every session state maps to one glyph and color role; a terminal maps by its state: running, a clean exit, or a failed exit |
| `AttentionList.build` | needs you, then errors, then limits; oldest first within each; empty when none |
| `SessionRowText` | line 2 is `model · activity`, drops a missing half, is absent when both are missing |
| `InspectorContent.build` | session vs no-session sections; hides context and tasks when empty; repo rows needs-you first |
| `KeyHints.for` | each context's hints; Esc only under `PROMPT`; every hint's key maps to a command through `TabKeyMap` / `BoardKeyMap` |
| `ShellLayout.columns` | the three width bands; collapse and toggle choices; the 80-column rule |
| `Meter.cells` | rounding, 0%, 100%, over 100%, width in whole cells |

Views are checked by rendering them to PNG with fixture data through the off-screen `NSHostingView`
harness, one image per step, shown to the user and never committed.

Before the pull request: `swift test`, a release build, and a warnings-as-errors build, as CI runs
them.

## 9. Delivery

One branch, `ui/tui-shell`, in its own worktree off `origin/main`, with one commit (or a few) per step:

1. Tokens and glyph table (`Theme`, `TUIGlyph`, `Meter`) and shared pieces: section header, tree row,
   meter, key hint, mode badge, raised block.
2. Opaque surface and terminal background.
3. Left column.
4. Center: tab row with merged header, prompt block.
5. Inspector, replacing the agents column (panel and torn-off windows).
6. Hint bar and narrow-panel layout.
7. Cloud removal.
8. Cleanup: dead code, README.

The user sees a rendered screenshot after steps 3–6. One pull request at the end.
