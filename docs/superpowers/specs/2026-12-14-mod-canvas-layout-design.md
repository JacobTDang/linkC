# Mod canvas layout, styled mod elements, mod connectors, attention keys

One pull request, four parts. Each part is built on its own branch off `feat/mod-canvas-layout` and merged back.

## 1. Layout (branch `feat/mcl-layout`)

Today the panel is `[project tree | center | inspector]`.

New default: `[left column | center | mod canvas]`.

- **Left column.** It holds the project tree, then the inspector's sections: the session header, `usage`, `in this repo`, and any mod `$.inspector.section`s. The column's height is divided evenly among the sections shown. Each section scrolls on its own when its content is taller than its share, with a visible scroll bar. The attention block and the footer (`+ new`, `≡ menu`) stay where they are. With no session selected, the inspector part shows what it shows today with no session.
- **Mod canvas.** A right column that draws mod surfaces added with the new `$.canvas.section(id, title, render)` call, under the new permission `canvas`. The sections stack, divided evenly, each scrolling. With no canvas sections, it is an empty column with one dim line: `no mod draws here — $.canvas.section`.
- **Resizable canvas.** Drag the hairline on the canvas's left edge to change its width. The width is kept between 160 pt and half the window, and saved in `AppPreferences`. Double-click the hairline to return to 240 pt.
- **Folding.** The current rules still apply. The terminal keeps at least 80 columns. If the canvas would take those columns away, it folds into the overlay, as the inspector does now. The stacked layout (window under 600 pt) is unchanged.
- **Settings** (Settings > Layout, a new page in the one-page-at-a-time settings):
  - *Inspector side:* `left` (the new default: inspector sections in the left column and the canvas on the right) or `right` (the old layout: the inspector on the right and the canvas off).
  - *Section order:* the order of the left column's sections (tree, session, usage, in this repo, mod sections). Each one can be hidden. The tree can't be hidden.
  - *Mod canvas:* on or off.
  - All of these are saved in `AppPreferences` and take effect at once.

## 2. Styled elements and session labels (branch `feat/mcl-style`)

- **Tone everywhere.** `tone?` on `List` items, `Meter`, `Button`, `Row` and `Column`. A tone set on a row or column applies to its children unless a child sets its own. The tones are those `$.toast` takes: `primary`, `secondary`, `tertiary`, `attention`, `error`, `success`, plus `working`.
- **Custom colours.** A `color?` field on `Text`, `List` items, `Meter`, `Button` and `Badge`: `#RRGGBB` only, anything else is an error. `color` wins over `tone`. It is drawn as given, whatever the theme.
- **`Badge` element.** `$.ui.Badge({ text, tone?, color? })`: one short label (at most 24 characters) in a filled pill, with the label colour as the fill at low opacity and as the text colour. It is allowed in bottom-bar widgets.
- **Session labels in the tree.** `$.session.label(id, { text, tone?, color? })` and `$.session.unlabel(id)`, under the new permission `sessions:label`. A label shows as a badge on the session's row in the project tree, between the title and the age. Example: `orchestrator` on one session, `tutor` on another. A row shows at most 2 labels; with more than 2, it shows 2 and `+n`. Draw them the way the existing `orch` tag (**Label as orchestrator**) is drawn on the row, and show them beside it. Labels belong to the mod that set them and go away when the mod is turned off, reloaded or declined. Persistence is the mod's own job, through `$.store`, and it sets labels again on load. An unknown session id throws.

## 3. Connectors (branch `feat/mcl-connectors`)

Each connector is a permission that the mod declares in `mod.json`, with what it reaches. The trust prompt lists exactly those targets. A new target means a new trust prompt, just as a new permission does today.

- **`$.open(target)`**, permission `open`. It opens an `https://` or `http://` URL, a file inside what `$.fs` reaches, or an app by bundle id (`app:com.apple.iCal`). It uses `NSWorkspace`. Any other scheme throws.
- **`$.http.fetch(url, { method?, headers?, body? })`**, permission `net`, with `"net": ["api.github.com", …]` in `mod.json`. Only https. The host must match the list exactly (no wildcards). It returns a Promise of `{ status, headers, text }`. Limits: a 30 s timeout, a 5 MB response, at most 4 requests in flight per mod. Redirects to a host not on the list fail. The mod holds any token it needs itself, in `$.store`, and linkC holds no credential.
- **`$.exec(command, args)`**, permission `exec`, with `"exec": ["gh", "/abs/path/script.sh"]` in `mod.json`. `command` must be exactly one of the listed entries. A bare name is found on the user's login-shell `PATH`, once, at trust time, and the absolute path found is shown in the trust prompt. `args` is an array of strings, never passed through a shell. The working directory is the mod's project (a repo mod) or the home folder (a user mod). It returns a Promise of `{ code, stdout, stderr }`. Limits: a 60 s timeout (the process is killed after it), 2 MB of output per stream, at most 2 commands at once per mod.
- Promises settle on the mod's own queue. A rejection the mod doesn't catch is reported the same way an uncaught throw is.
- None of these is allowed inside `render`.

## 4. Attention and history keys (branch `feat/mcl-nav`)

- **⌥S** opens the first session in the attention block's order (the order the block lists it in, oldest first). Pressing it again while that session is still in the block goes to the next one in the queue. After the last one it wraps to the first. With nothing waiting, the hint bar says `nothing needs you`.
- **⌥A / ⌥D** go back and forward through the history of what was on screen: sessions, screens, the board, mod tabs and the split. It works like a browser: a new visit after going back drops the forward history. Entries for sessions that have ended or tabs that no longer exist are skipped. The history keeps at most 50 entries and is not saved across launches.
- linkC takes the three keys only while one of its windows is key, the way ⌥Q works. Inside a terminal they no longer type `ß`, `å` and `∂`. The Settings > Keys list (or the hint bar's key list) shows them.

## Out of scope

Wildcard hosts, a shell for `$.exec`, and any credential storage in linkC.
