# linkC mods — design

## Purpose

A mod extends linkC without changing linkC itself. With a mod, you can:

- draw UI in linkC's surfaces;
- react to what agents do;
- add commands;
- restyle linkC.

Writing one is easy: a mod is a folder with two files. Mods can be personal, or they can live in a repo and apply only to that project.

The first real mod is the progress tab for the roblox-automation repo. Its agents push progress and screenshots to it while they work.

## A mod

```
<mod folder>/
  mod.json     { "name": "progress", "version": "1.0.0", "permissions": ["tab", "fs:read", "data"] }
  index.ts     export function register($: LinkC) { … }
```

- `mod.json` holds:
  - `name`: lowercase, digits and `-`, unique per scope;
  - `version`;
  - optional `description`;
  - `permissions`.
- `index.ts` exports `register($)`. It may export `unregister()`.
- Several files are allowed: `index.ts` may import relative `.ts` files from the mod folder. Imports of anything else are refused at load, with an error.

### Where mods load from

| Scope | Folder | Active |
|---|---|---|
| User | `~/Library/Application Support/linkC/mods/<name>/` | everywhere |
| Repo | `<project>/.linkc/mods/<name>/` | only for that project: its tab, its sessions' events, its inspector and sidebar while the project is selected |

**Trust.** A repo mod is code that the repo ships, so it runs only after you trust it.

- The first time linkC sees a repo mod, or a new version, or changed permissions, linkC shows one prompt: "Trust mod `progress` from roblox-automation? It can: add a tab, read files in this repo, receive agent data."
- The answer is kept per (project, mod name, version and permissions hash).
- A declined mod lists as declined in **Settings > Mods** and can be trusted there later.
- User mods are trusted by being installed.

**Turning mods on and off.** Settings > Mods lists every mod found with its:

- scope;
- state (on / off / declined / error);
- last error;
- permissions.

Each mod has a toggle.

## Runtime

- Every mod runs in its own `JSVirtualMachine` on a thread of its own. A `ModHost` on the main actor calls the mods and applies what each call came to; it does not wait for them.
- **TypeScript.** Types are stripped by a vendored Sucrase standalone build. Sucrase is MIT, has no dependencies of its own, and is bundled as a resource. It runs in a separate transform context. `import`/`export` are rewritten to a small CommonJS-style loader limited to the mod folder.
- **Hot reload.** An `FSEvents` watch on each active mod folder triggers a reload about 300 ms after the last write. A reload does three things in order:
  1. calls `unregister`;
  2. drops everything the mod registered (tabs, sections, widgets, listeners, commands, theme);
  3. runs `register` again in a fresh context.
- **Failing loud.** The mod turns off, shows a toast `mod progress: <message> (index.ts:12)` and records the error in Settings > Mods when any of these happens:
  - a load or transform error;
  - a throw from `register`;
  - a throw from a callback;
  - a render that returns something invalid.

  The error is also logged with `NSLog`. linkC never crashes and never silently ignores the error.
- **Runaway protection.** A callback that runs longer than 250 ms is cut off with `JSContextGroupSetExecutionTimeLimit`, and the mod is turned off with an error.
- **Rendering.** Render functions are pure: `() => Element[]`. linkC calls them when the mod asks with `$.ui.refresh()`, or when the mod's `$.store`/`$.data` changes. There is no polling.

## The `$` API (v1)

Every call that needs a permission the mod does not declare throws `permission "<p>" not declared in mod.json`.

### UI surfaces

| Call | Permission | Where it shows |
|---|---|---|
| `$.tab.add(id, title, render)` | `tab` | A tab in the project's tab strip, beside "board". User mods: every project. Repo mods: their project. |
| `$.inspector.section(id, title, render)` | `inspector` | A section in the right column, below the built-in sections, while the mod's scope is selected. |
| `$.sidebar.section(id, title, render)` | `sidebar` | A block under the project's rows in the left column. |
| `$.bar.widget(id, render)` | `bar` | A slot in the bottom bar, right of the built-in hints and left of the working count. One line only. |

### Elements

Elements are plain objects built with `$.ui.*`. linkC draws them in its monospace TUI style with Theme colors. A mod cannot set fonts, frames or pixel sizes.

| Element | Fields |
|---|---|
| `Text` | `text`, `tone?` (`primary` / `secondary` / `tertiary` / `attention` / `error` / `success`), `bold?` |
| `Meter` | `label`, `value` (0…1), `detail?` |
| `List` | `items`: `{ glyph?, title, detail?, onClick? }` |
| `Image` | `path` (inside the mod folder, the project, or data the mod received), `maxHeight?` in rows |
| `Markdown` | `text` |
| `Row` / `Column` | `children` |
| `Button` | `title`, `onClick` |
| `Divider` | — |

If a render returns anything that is not an element, the render fails loud as described under Runtime.

### Events

`$.events.on(name, fn)` needs the `events` permission. `fn` gets a plain snapshot, not live objects.

| Event | Payload |
|---|---|
| `session.started` / `session.ended` | `{ id, agent, title, project }` |
| `session.working` / `session.idle` / `session.waiting` | the same, plus `since` |
| `task.delegated` / `task.done` | `{ id, title, from, to, project }` |
| `limit.hit` / `limit.cleared` | `{ agent, window, resetsAt }` |
| `project.selected` | `{ path }` |

A repo mod gets only its own project's events.

### Commands

`$.command.add({ id, title, shortcut?, run })` needs the `commands` permission.

- The command appears in the ⌘K prompt bar's command list.
- `shortcut` uses the form `"opt+shift+p"`. It is active only while linkC is focused.
- A shortcut that clashes with a built-in shortcut or another mod's is refused when the mod loads.

### Themes

`$.theme.define({ name, palette: { background, raised, textPrimary, …, attention, success, error }, glyphs?: { working, idle, needsYou, shell } })` needs the `theme` permission.

- Defined themes are listed in **Settings > Theme**, and one is active at a time.
- Only user mods may define themes.

### Effects and data

| Call | Permission | Notes |
|---|---|---|
| `$.toast(text, tone?)` | none | |
| `$.session.list()` | `sessions` | Snapshots. |
| `$.session.send(id, text)` | `sessions:send` | Pasted and submitted the way linkC delivers messages. Repo mods may target only their own project's sessions. |
| `$.store.get(key)` / `$.store.set(key, value)` | none | JSON values, saved per mod in Application Support. |
| `$.fs.read(path)` / `$.fs.list(path)` / `$.fs.watch(path, fn)` | `fs:read` | Paths are inside the project for a repo mod, inside the mod folder for a user mod. Reads cap at 2 MB. |
| `$.data.on(fn)` / `$.data.latest()` | `data` | Agent-pushed data; see the agent bridge below. |
| `$.ui.refresh()` | none | |

The `fs` permission is read-only, and v1 has no network and no process access. A mod that needs those asks an agent through `$.session.send`, or a user mod reads files that a script writes.

## Agent bridge

A new MCP tool, `linkc_mod_post({ mod, data, image? })`, lets any agent send data to a mod:

- `mod` is the mod name, resolved in the caller's project first and then among user mods.
- `data` is any JSON value up to 64 KB.
- `image` is an optional path to a PNG or JPEG, which linkC copies into the mod's data folder.

The MCP writes the post to `~/Library/Application Support/linkC/mod-posts/<project-hash>/<mod>/<timestamp>.json`, and the app watches that folder. The mod receives `{ data, image?, from: { agent, sessionId? }, at }` through `$.data.on`. `$.data.latest()` returns the newest post, so a reloaded mod redraws at once.

Posts are kept for each mod, the last 50 of them, and older ones are deleted.

The tool returns an error in these cases:

- the mod is unknown;
- the mod is not trusted or is off;
- the post is over the size limit;
- the image is missing.

**Example.** The roblox-automation agent calls `linkc_mod_post({ mod: "progress", data: { step: "retest boo-louder", pct: 0.4 }, image: "progress/critic/frames/…/sheet-01.jpg" })`. The progress tab redraws with the new meter and the screenshot.

## Tooling

- `linkc mod new <name> [--repo]` creates a mod folder with:
  - `mod.json`;
  - an `index.ts` showing one tab;
  - `linkc.d.ts`, the full typed `$` API;
  - a `tsconfig.json`.
- `linkc mod check [path]` does two things:
  - parses `mod.json`;
  - loads the mod in a headless `ModHost` with stub surfaces, runs `register` and every render once, and reports errors with file:line.

  It exits non-zero on any error.
- `docs/mods.md` is the guide, with the API reference and the two example mods.
- Example mods in the repo:
  - `mods-examples/session-sounds`, which plays a sound when a session waits;
  - `mods-examples/progress`, the roblox-automation progress tab.

## Build order (each phase is its own PR)

1. **Runtime:**
   - `ModHost`, JSContext per mod, Sucrase transform, folder loader for both scopes;
   - `mod.json` validation, permissions, trust store and trust prompt, Settings > Mods;
   - hot reload, failing loud, the time limit;
   - `$.toast`, `$.store`, `$.events`, `$.command`.
2. **UI:** elements and their SwiftUI renderer; the tab, inspector, sidebar and bar surfaces; `$.ui.refresh`; `$.fs`.
3. **Agent bridge:** `linkc_mod_post`, the post store and watch, `$.data`, `$.session`. Then the roblox-automation progress mod in that repo.
4. **Themes:** `$.theme.define` and the Settings > Theme picker.
5. **Tooling:** `linkc mod new` / `linkc mod check`, `docs/mods.md`, the example mods.

## Testing

- `ModHost` is tested in LinkCKit with in-memory mod folders. It is checked for:
  - the transform and the import limits;
  - permission refusals;
  - errors that turn a mod off and record file:line;
  - the time limit;
  - hot reload dropping registrations;
  - the repo scope limiting events, sessions and fs paths.
- The trust store is tested for the cases that ask again: a new version, a changed permission set, and declined.
- Elements are tested by decoding JS values into the Swift `ModElement` enum, including the failures on invalid trees.
- For the agent bridge, an MCP tool test checks the size and unknown-mod errors, and a test checks that a post reaches `$.data.on`.
- `linkc mod check` is run against the example mods in tests.
