# linkC mods

A mod adds to linkC. It can draw a tab or a panel, play a sound, react to what agents do, add a command,
take data that an agent posts, and restyle linkC. With connectors it can open links and apps, reach the web
hosts it names, and run the programs it names.

A mod is a folder with `mod.json` and `index.ts`. Web mods also include a built `web/` folder. linkC runs the TypeScript in JavaScriptCore and
hands it one object, `$`. Everything a mod does goes through `$`.

This guide covers what a mod can do, what linkC checks, and the tools for writing one. The design is in
[the spec](superpowers/specs/2026-12-06-linkc-mods-design.md). Two finished mods are in
[`mods-examples/`](../mods-examples).

## Start a mod

```sh
linkc mod new hello          # ~/Library/Application Support/linkC/mods/hello
linkc mod new hello --repo   # <this git repo>/.linkc/mods/hello
```

`mod new` makes four files and prints the folder:

| File | What it is |
|---|---|
| `mod.json` | The name, version and permissions. The new mod asks for `tab`. |
| `index.ts` | One tab with a heading and a line of text. |
| `linkc.d.ts` | The types of `$`. Your editor reads them; linkC does not. |
| `tsconfig.json` | Strict, no output, target ES2020, over `*.ts`. |

It refuses a name `mod.json` would refuse, and it refuses a folder that exists. Edit `index.ts` and save: linkC
loads the mod about 300 ms later.

To check a mod without linkC, run this in its folder (or pass a path):

```sh
linkc mod check
linkc mod check ~/Library/Application\ Support/linkC/mods/hello
```

The check loads the mod the way linkC does. It grants every permission the mod declares and does not ask about
trust. It runs `register`, draws every tab, section and widget once, then runs `unregister`. It keeps what the
mod stores and what agents post in a folder of its own, which it removes.

- On success it prints `ok <name> <version>: <n> surface(s), <n> command(s)` and exits 0.
- Otherwise it prints each error as linkC would show it, such as `mod hello: boom (index.ts:12)`, and exits 1.
- A folder that is not there, or has no `mod.json`, is an error too.
- A folder at `<project>/.linkc/mods/<name>` is checked as a repo mod of that project: `$.fs` reads the
  project. Any other folder is checked as a user mod.

The check does not type-check. To check types, run `tsc -p .` in the mod folder.

## Where mods load from

| Scope | Folder | Runs |
|---|---|---|
| User | `~/Library/Application Support/linkC/mods/<name>/` | For every project. linkC does not ask. |
| Repo | `<project>/.linkc/mods/<name>/` | Only while that project is selected, and only once you trust it. |

- A repo mod loads only for projects linkC knows: the ones in its sidebar.
- Hidden folders, loose files and folders that belong to other tools are skipped.
- A mod's name is its folder's name. The same name in two scopes is two mods.
- Mods load in this order: user mods, then repo mods by project, each by name.

## Trust

A repo mod is code that the repo ships, so it runs only after you trust it.

- linkC asks once: `Trust mod "progress" from roblox-automation?` The prompt lists what the mod can do.
- The answer is kept for exactly one version, permission set and code hash. User mods are never asked.
- The permission set includes the hosts in `"net"` and the programs in `"exec"` with their argument rules.
  The prompt lists each one. A program named without a path shows the path linkC found for it, then the
  arguments it may have: `run these programs: gh (/opt/homebrew/bin/gh) only as: pr list <one argument>`, or
  `gh (/opt/homebrew/bin/gh) — any arguments` for a bare entry. A new host, program or argument rule asks
  again. So does a program found at another path, or one whose bytes changed: linkC keeps the SHA-256 of each
  program's file with the answer.
- The code hash covers `mod.json` and every `.ts` file in the folder, at any depth, except paths with a name
  that starts with `.` and `node_modules`. `linkc.d.ts` counts. For a web mod it also covers the bundled
  assets under `web/`. Any change to these files asks again.
- A mod that is not trusted is listed as `declined` in **Settings > Mods**, where it has a **Trust** button.
  A declined answer is not asked again until the code changes.
- linkC reads the code once and runs what it read. What you are asked about is what runs.
- Every save of a repo mod's code asks again. Write the mod as a user mod, then copy it into `.linkc/mods`.

## mod.json

```json
{
  "name": "progress",
  "version": "1.0.0",
  "description": "optional",
  "permissions": ["tab", "data"]
}
```

A mod with connectors lists what they reach:

```json
{
  "name": "pulls",
  "version": "1.0.0",
  "permissions": ["tab", "open", "net", "exec"],
  "net": ["api.github.com"],
  "exec": [
    { "command": "gh", "args": ["pr", "list", "--json", "*"] },
    { "command": "gh", "args": ["pr", "view", "**"] },
    "/Users/me/bin/sync.sh"
  ]
}
```

| Field | Rule |
|---|---|
| `name` | Required. Lowercase letters, digits and `-`, not starting with `-`. Must equal the folder name. |
| `version` | Required. `1`, `1.2` or `1.2.3`, with an optional `-suffix` or `+suffix`. At most 32 characters. |
| `description` | Optional string. |
| `permissions` | Optional array of the strings below. An unknown string is an error. |
| `net` | Required with `net`, refused without it. The hosts `$.http.fetch` may reach: exact names in lowercase, such as `api.github.com`. No wildcard, scheme, port or path. At most 32. |
| `exec` | Required with `exec`, refused without it. What `$.exec` may run, at most 32 entries. An entry is `{ "command", "args" }`, or a bare command, which allows any arguments. `command` is a name such as `gh`, found on your login shell's `PATH`, or an absolute path, in printable text. `args` holds one rule for each argument: `"*"` matches exactly one argument, a last `"**"` matches all the arguments left (none too), and any other string matches that argument exactly. Several entries may name one command. At most 64 rules in an entry, each printable and at most 1024 characters. |

Other keys are ignored. Declare only what the mod uses: you read the list in the trust prompt.

## Permissions

A call without its permission throws `permission "<name>" not declared in mod.json` and turns the mod off.

| Permission | Gates | The trust prompt says |
|---|---|---|
| `tab` | `$.tab.add` | add a tab |
| `web` | a bundled web tab | display a bundled web interface that runs JavaScript |
| `inspector` | `$.inspector.section` | add an inspector section |
| `sidebar` | `$.sidebar.section` | add a sidebar section |
| `bar` | `$.bar.widget`, `$.bar.top` | add a line to the top or bottom bar |
| `canvas` | `$.canvas.section`, `$.canvas.web` | add a mod canvas section |
| `events` | `$.events.on` | watch agent activity |
| `commands` | `$.command.add` | add commands |
| `fs:read` | `$.fs.read`, `$.fs.list`, `$.fs.watch` | read files in this repo |
| `data` | `$.data.on`, `$.data.latest`, and being the target of `linkc_mod_post` | receive agent data |
| `sessions` | `$.session.list` | read your sessions |
| `sessions:send` | `$.session.send` (a separate grant: it does not include `sessions`) | send text to your sessions |
| `sessions:label` | `$.session.label`, `$.session.unlabel` (a separate grant: it does not include `sessions`) | label your sessions in the project tree |
| `theme` | `$.theme.define` | restyle linkC |
| `open` | `$.open` | open links, files in this repo and apps |
| `net` | `$.http.fetch`, to the hosts in `"net"` | reach these hosts over https (port 443): `<hosts>` |
| `exec` | `$.exec`, of the entries in `"exec"` | run these programs: `<programs and their arguments>` |

No permission is needed for `$.toast`, `$.sound`, `$.store`, `$.ui.*` and the `Image`, `Video` and `Audio` elements.

## Code

- The entry file is `index.ts`. It must export `register($)`. It may export `unregister()`.
- Sucrase strips the types and turns `import` and `export` into plain JavaScript. It does not type-check. There is
  no JSX. Modern syntax such as `?.` and `??` runs as written. Lines do not move, so a line in an error is a
  line in your file.
- A mod may import relative `.ts` files in its own folder: `./x` finds `x.ts` or `x/index.ts`. linkC refuses bare
  names (`lodash`, `node:fs`), absolute paths, `.json` and `.js` files, hidden paths, `node_modules` and a
  link that leads out of the folder.
- The runtime is plain JavaScriptCore. There is no DOM and no Node. The network and other programs are
  reached only through `$.http.fetch` and `$.exec`. There is no `setTimeout`, `setInterval`, `fetch`,
  `TextEncoder` or `URL`.
- Promises and `async` functions work. A promise's callbacks run before the call that settled it returns,
  under that call's 250 ms. A rejection that nothing catches turns the mod off, as a throw does.
- `console.log`, `info`, `warn`, `error` and `debug` write to the system log, tagged with the mod.
- Code limits: 16 MB a file, 64 MB in all.

### How calls run

Each mod runs on a thread of its own. A slow handler holds up neither linkC nor another mod, but it holds up the
mod's own clicks and drawing. A handler that takes over 50 ms is noted in the log.

- A mod is called with one thing at a time. A click or a command goes first, then a render that is due, then the
  events, posts, folder changes and promise results that wait, oldest first. Two mods hear the same event in either order.
- Changes in a watched folder that come while the mod is busy become one more call of the `$.fs.watch` handler,
  which starts after the last of them.
- What a call shows or publishes (`$.toast`, `$.sound`, `$.web.publish`, labels, themes, commands) appears when the
  call ends. Files, the store, `$.open`, `$.session.send`, `$.http.fetch` and `$.exec` act at once.
- `$.session.list()` gives the same list however often one call asks.
- When a mod is turned off, reloaded or its project leaves in the middle of a call, the call has no effect from
  then on: every `$` call in it throws `the mod was stopped`, and what it was going to show is dropped. `unregister`
  runs next, and a new `register` after that.

## The `$` API

Every call can throw: bad arguments, a missing file, a missing permission. An uncaught throw turns the mod off.

| Call | Needs | What it does |
|---|---|---|
| `$.toast(text, tone?)` | none | Shows `mod <name>: <text>` in the hint bar. |
| `$.sound(name)` | none | Plays a macOS system sound. |
| `$.store.get(key)` | none | Reads a saved JSON value. A key never set gives `undefined`. |
| `$.store.set(key, value)` | none | Saves a JSON value and draws the mod again. |
| `$.events.on(name, fn)` | `events` | Calls `fn(payload)` when the event happens. |
| `$.command.add({ id, title, shortcut?, run })` | `commands` | Adds a command to the prompt bar. |
| `$.data.on(fn)` | `data` | Calls `fn(post)` once for each post an agent sends. |
| `$.data.latest()` | `data` | The newest post, or `null`. |
| `$.session.list()` | `sessions` | `[{ id, agent, title, project, state, since, worker, role, parent, subagents, task }]`. |
| `$.session.send(id, text)` | `sessions:send` | Queues a note to a session. |
| `$.session.label(id, { text, tone?, color? })` | `sessions:label` | Shows a badge on the session's row in the project tree. |
| `$.session.unlabel(id)` | `sessions:label` | Takes the mod's badge off the session's row. |
| `$.tab.add(id, title, render)` | `tab` | A tab in the project's tab strip. |
| `$.inspector.section(id, title, render)` | `inspector` | A section of the inspector, under its own sections: with the inspector on the left, under `usage` in the left column. While `render` gives `[]` it is not there. |
| `$.sidebar.section(id, title, render)` | `sidebar` | A block of the left column, under the project's rows. |
| `$.canvas.section(id, title, render)` | `canvas` | A section of the mod canvas, the right column. |
| `$.canvas.web(title)` | `canvas`, `web` | The mod's web page as a section of the mod canvas. |
| `$.bar.widget(id, render)` | `bar` | One line in the bottom bar. |
| `$.bar.top(id, render)` | `bar` | One line in the bar at the top, beside this Mac's figures. |
| `$.ui.refresh()` | none | Draws the mod again soon. |
| `$.ui.Text`, `Meter`, `Graph`, `List`, `Image`, `Video`, `Audio`, `Markdown`, `Row`, `Column`, `Button`, `Badge`, `Divider` | none | Build elements. |
| `$.fs.read(path)` | `fs:read` | UTF-8 text, at most 2 MB. |
| `$.fs.list(path)` | `fs:read` | `[{ name, isDirectory, size }]`, sorted by name, at most 5000. |
| `$.fs.watch(path, fn)` | `fs:read` | Calls `fn()` after changes in a folder. At most 8 per mod. |
| `$.theme.define(spec)` | `theme` | Adds a theme. See Themes. |
| `$.open(target)` | `open` | Opens a link, a file or folder, or an app. |
| `$.http.fetch(url, options?)` | `net` | A Promise of `{ status, headers, text }`. |
| `$.exec(command, args?)` | `exec` | A Promise of `{ code, stdout, stderr }`. |

### Messages: `$.toast`

- `tone` is `primary` (the default), `secondary`, `tertiary`, `attention`, `error`, `success` or `working`. Any
  other value throws `unknown tone "<x>"`. The `error` tone uses the error strip.
- The text is one line, at most 200 characters, and always starts with `mod <name>:`.
- A mod may show 3 messages in 10 seconds. The rest go to the log.
- Errors: `$.toast needs a text string`, and `a render must be pure: $.toast is not allowed inside it`.

### Sounds: `$.sound`

`name` is one of the macOS system sounds: `Basso`, `Blow`, `Bottle`, `Frog`, `Funk`, `Glass`, `Hero`, `Morse`,
`Ping`, `Pop`, `Purr`, `Sosumi`, `Submarine`, `Tink`.

- Anything else throws `$.sound: unknown sound "<x>" (use one of: ...)`. A call with no string throws
  `$.sound needs a sound name`. Inside a render it throws `a render must be pure: $.sound is not allowed inside it`.
- A mod may play 3 sounds in 10 seconds, apart from its messages. The rest go to the log.
- If macOS cannot play the sound, linkC says so in the error strip and the log, as `mod <name>: sound "<x>" ...`.

### Storage: `$.store`

- JSON values, saved per mod in Application Support. A stored `null` stays `null`: use `?? default`.
- Limits: 256 KB a key, 1 MB a mod.
- Errors: `$.store.get needs a string key`, `$.store.set: the value is not JSON`, and the size limits.
- `$.store.set` is not allowed inside a render.

### Commands: `$.command.add`

- `id` and `title` are non-empty strings. `run` is a function. The id is unique in the mod
  (`command "<id>" is already added`).
- The command shows when you type `>` in the prompt bar (⌘K). A repo mod's commands show only for its project.
- `shortcut` looks like `"opt+shift+p"`. It needs cmd, ctrl or opt, and one key. It works while linkC is
  focused. A shortcut that linkC or another mod already uses throws
  `shortcut "<x>" is already used by linkC` (or `by mod <name>`).

### Sessions: `$.session`

- `list()` gives `state` as `working`, `waiting`, `idle` or `ended`, and `since` as an ISO time. `worker` is true for
  a session linkC started to carry a delegated task, as a manager or a worker.
- `role` is what the session is for: `orchestrator`, `manager`, `worker` or null. It is the label the user gave it
  (right-click > **Label as**), else what linkC started it as. A session started with
  `linkc_delegate_task(role: "manager")` is a `manager` from its first moment.
- `parent` is the id of the session that delegated the work linkC started this one for. It stays when the task has
  ended, where `task` goes. It is null when none is known, or when a repo mod may not see that session. A worker
  that is given another task gets the parent of that one.
- No event says that a label changed. A manager linkC starts comes with `session.started`, its role already set.
- `subagents` lists the subagents a session runs now, as its agent's own files record them:
  `[{ id, name, title, type, step, since, activeAt }]`, where `name`, `type`, `step` and `activeAt` may be null.
  `[]` is none; **`null` is "linkC cannot tell"**, so do not draw it as none.

  | Agent | What is listed |
  |---|---|
  | Claude Code | Agents it started, background ones included, and named teammates (not while a teammate waits between turns). An agent started by a subagent is not listed. |
  | Codex | Agents its own thread started, while their turn runs. An agent started by a subagent is not listed. |
  | Any other | `null`: their files are not read for it. |

  One that has shown no sign of life for 10 minutes is left out, as it is everywhere in linkC.
- `task` is the task delegated through linkC that the session is carrying out, or null (none, or the project's inbox
  can't be read, which linkC logs):
  `{ id, title, state, since, from: { agent, sessionId } }`. `from.sessionId` is the session that delegated it, so
  it is the parent of this one. It is null when that session is not known, or when a repo mod may not see it
  because it is in another project.
- linkC sends no event when a subagent starts, moves on or ends. Read the list again from a handler you already have,
  such as `$.fs.watch`.
- `send(id, text)` queues 1 to 4000 characters. linkC delivers them as `[Peer Note from mod <name>]` when the
  session can take input. It throws for an unknown, ended or (for a repo mod) other-project session.
- `label(id, { text, tone?, color? })` shows a badge on the session's row in the project tree, after the
  title, beside the tag of its role (`orch`, `mgr` or `worker`). Its fields are a `Badge`'s: `text` is
  one line of 1 to 24 characters, `tone` and `color` as below. Labelling a session again replaces the mod's
  earlier label on it, so a mod has at most one label per session. A row shows at most 2 labels, in the order
  of Settings > Mods, then `+n` for the rest (their names are in its help).
- `unlabel(id)` takes the mod's label off the session. A session the mod never labelled is fine.
- Labels belong to the mod that set them: they go away when it is turned off, reloaded, fails or is declined.
  Keep what you need in `$.store` and set the labels again in `register`.
- `label` and `unlabel` throw for an unknown or (for a repo mod) other-project session:
  `$.session.label: no session "<id>"`. A bad label throws and nothing is shown: `$.session.label needs text, a
  string`, `$.session.label text must not be empty`, `$.session.label text is <n> characters, over the 24 limit`,
  `$.session.label tone must be one of ...`, `$.session.label color must be "#RRGGBB", six hex digits, not "<x>"`,
  `$.session.label has no field "<x>" (it has text, tone, color)`. Neither is allowed inside a render.
- A user mod sees every session. A repo mod sees only sessions whose folder is exactly its project, and those linkC
  started for the project in a git worktree (their `project` is the worktree's folder).

```ts
// mod.json: "permissions": ["sessions", "sessions:label"]
export function register($: LinkC): void {
  const roles = $.store.get<Record<string, string>>("roles") ?? {}
  for (const s of $.session.list()) {
    if (roles[s.id] === "orchestrator") $.session.label(s.id, { text: "orchestrator", tone: "attention" })
    if (roles[s.id] === "tutor") $.session.label(s.id, { text: "tutor", color: "#2A9D8F" })
  }
}
```

The managers of each orchestrator, with the workers of each manager:

```ts
// mod.json: "permissions": ["sessions", "events", "tab"]
export function register($: LinkC): void {
  $.tab.add("team", "team", () => {
    const all = $.session.list().filter((s) => s.state !== "ended")
    const startedBy = (id: string) => all.filter((s) => s.parent === id)
    return all.filter((s) => s.role === "orchestrator").flatMap((lead) => [
      $.ui.Text({ text: lead.title }),
      ...startedBy(lead.id).filter((s) => s.role === "manager").flatMap((m) => [
        $.ui.Text({ text: `  ${m.title}: ${m.state}` }),
        ...startedBy(m.id).map((w) => $.ui.Text({ text: `    ${w.title}: ${w.state}`, tone: "secondary" })),
      ]),
    ])
  })
  for (const name of ["session.started", "session.working", "session.idle", "session.waiting", "session.ended"] as const) {
    $.events.on(name, () => $.ui.refresh())
  }
}
```

### Files: `$.fs`

- A repo mod reads its project. A user mod reads only its own folder.
- A path that leaves that folder by `..`, an absolute path or a link throws. It does not return nothing.
- Errors: `no such file "<x>"`, `is a folder, not a file`, `is not UTF-8 text`, the 2 MB limit,
  `no such folder "<x>"`. `$.fs.watch` takes a folder only.
- A folder that is missing makes `list` and `watch` throw, so check with `$.fs.list` on the parent first.

### Links, files and apps: `$.open`

- `$.open` works only while a click or a command runs: it opens what you asked for. Anywhere else (in
  `register`, an event or data handler, a watch callback, a promise callback) it throws
  `$.open works only while a click or a command runs: it opens what the user asked for`.
- `target` is one of these:
  - an `https://` or `http://` link, opened in your browser;
  - a file or folder that `$.fs` would reach (a repo mod's project, a user mod's own folder), opened by its
    app or in the Finder;
  - `app:<bundle id>`, such as `app:com.apple.iCal`, which opens that app.
- Any other scheme throws: `file:`, `javascript:`, `mailto:` and the rest.
- A file that could run code when opened throws `$.open: "<x>" could run code when opened, so it is not
  opened`. That is an app or other bundle, a script, a program, an installer, a `.webloc` or other link file,
  and any file you may execute. A file that is not text, a picture, sound, video or a document throws too.
- A missing file throws `$.open: no such file "<x>"`. A path outside what `$.fs` reaches throws as `$.fs` does.
- An app that is not installed throws `$.open: no app has the bundle id "<x>"`.
- linkC finds the app that will open the target (the app itself, or the app that opens the link or file) and
  opens with that app only. It must be in `/Applications`, `/System/Applications`, `~/Applications` or
  `/System/Library/CoreServices`, links followed. Safari, whose real folder is on the sealed system volume,
  counts. An app anywhere else, such as inside a repo, throws `$.open: the app "<x>" is not opened: it is not
  in /Applications, …`, and a link or file it would open throws `$.open: not opened: the app that opens it is
  not in /Applications, …`.

### The network: `$.http.fetch`

```ts
const token = $.store.get<string>("token")
$.http.fetch("https://api.github.com/user/repos", { headers: { Authorization: `token ${token}` } })
  .then((r) => { repos = JSON.parse(r.text); $.ui.refresh() })
  .catch((e) => $.toast(e.message, "error"))
```

- Only `https`, on port 443. The URL's host must be in `"net"` exactly: `api.github.com` does not allow
  `uploads.github.com`. A redirect to a host that is not in the list, to another port, or to `http`, fails
  the request.
- `options` is `{ method?, headers?, body? }`. `method` is `GET` (the default), `HEAD`, `POST`, `PUT`,
  `PATCH` or `DELETE`. `headers` is an object of strings. `body` is a string, at most 5 MB, and a `GET` or
  `HEAD` has none. linkC sets `Host`, `Content-Length`, `Connection` and the like; a mod that sets them throws.
- The promise resolves with `{ status, headers, text }` for any status, `404` included. Header names are in
  lowercase. It rejects when there is no answer, the answer is over 5 MB or not UTF-8 text, a redirect leaves
  the list, or 30 s pass.
- A mod may have 4 requests in flight. A fifth throws `$.http.fetch: a mod may have at most 4 requests at once`.
- linkC sends no cookie, cache or credential of its own or of macOS. A token the mod needs is the mod's: keep
  it with `$.store`. linkC holds no credential.
- Turning the mod off, or a reload, cancels what it has in flight.
- Errors at the call: `only https is fetched`, `only port 443 is fetched`, `"<host>" is not in mod.json's
  "net" list`, and bad options.

### Programs: `$.exec`

```ts
$.exec("gh", ["pr", "list", "--json", "number,title"])
  .then((r) => { if (r.code === 0) pulls = JSON.parse(r.stdout); $.ui.refresh() })
```

- `command` is a command of `"exec"`, written the same way. A name such as `gh` is looked up once, when the
  mod loads, in the absolute folders of your login shell's `PATH`. The path found is shown in the trust prompt,
  and only that file runs, with the bytes it had when the mod loaded. A program that is not found, or cannot be
  read, turns the mod off: `exec command "gh" is not on your login shell's PATH (mod.json)`. A program changed
  since the mod loaded is not run: the call rejects, and turning the mod off and on pins the new one (a repo
  mod asks for trust again).
- The arguments must match an entry for that command: with
  `{ "command": "gh", "args": ["pr", "list", "*"] }`, `$.exec("gh", ["pr", "list", "--web"])` runs and
  `$.exec("gh", ["auth", "token"])` throws `$.exec: mod.json's "exec" list does not allow "gh" with these
  arguments`. A bare entry allows any arguments: list a program bare only if any use of it is safe, since many
  programs (`gh`, `git`) can read your tokens or run other code with the right arguments.
- `args` is an array of strings, passed to the program as they are. There is no shell: `$(…)`, `;`, `|`,
  `*` and `~` are plain text. To use a shell, list a script by its absolute path.
- The program runs in the mod's project (a repo mod) or your home folder (a user mod). Its input is empty. Its
  environment holds only `PATH` (your login shell's), `HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `LANG`,
  the `LC_*` variables, and `TERM=dumb`. Nothing else of linkC's reaches it, and a mod cannot add to it.
- The promise resolves with `{ code, stdout, stderr }`, whatever the exit code. It rejects when the program
  cannot start, is ended by a signal, writes more than 2 MB to either stream, writes text that is not UTF-8, or
  runs longer than 60 s. linkC kills the program, and what it started, in those cases. It also rejects when
  the program exited but something it started keeps its output open for 2 s more: the call does not wait for
  it.
- A mod may run 2 programs at once. A third throws `$.exec: a mod may have at most 2 programs at once`.
- Turning the mod off, or a reload, kills what it runs.

### Drawing: surfaces and `render`

- A surface is a tab, an inspector section, a sidebar section, a canvas section or a line in a bar. Its
  `render` is `() => Element[]`. It takes no arguments.
- Where the inspector is depends on Settings > Layout. With the inspector on the left (the default), its sections
  stack in the left column under the project tree, and the right column is the mod canvas. With it on the right,
  the inspector is the right column and the canvas is off.
- The mod canvas stacks its sections top to bottom, each with an even share of the column's height. A section
  taller than its share scrolls on its own. With no canvas section, the column shows one dim line. The user can
  drag the canvas's left edge to change its width or turn the canvas off in Settings > Layout. It is drawn narrower
  than that where the terminal would have under 80 columns, and folds into an overlay when 160 points do not fit.
- A user mod's surfaces show for every project. A repo mod's show only while its project is selected.
- linkC draws when the mod loads, after `$.ui.refresh()` and after `$.store.set`. Event handlers, data handlers,
  watch callbacks, clicks and commands do not draw by themselves: call `$.ui.refresh()`.
- A render must be pure. `$.ui.refresh()`, `$.store.set`, `$.toast`, `$.sound`, `$.theme.define`, `$.session.label`,
  `$.session.unlabel`, `$.open`, `$.http.fetch` and `$.exec` throw inside it.
- Ids are unique per kind, and a mod may add at most 16 surfaces of one kind.
- A tab can share the screen with terminals in the project's split. Drag its tab onto the edge of a terminal (or
  a terminal's tab onto the edge of the mod tab), as you split two terminals, or right-click it and choose Open
  Beside. A pane is 440 points wide or more until the user sizes it, or less in a small window, and as narrow as 120 after that. When the panes do not all fit, their row
  scrolls sideways, and a sideways swipe over the tab moves the row, not the page in it. The pane draws the same elements as
  the tab and redraws with it. A click in it gives it the split's focus, but the selected session stays the
  terminal you had. The pane's `×` (or dragging its title onto the tab strip) takes it out of the split, and the
  tab stays. When the mod reloads, is turned off or declined, or no longer shows for the project, its pane
  leaves the split; a split with one pane left ends. A split holding a mod tab opens in its own window like any
  split (right-click one of its tabs, `Open Group in Window`). A mod tab alone does not.
- A render that returns something that is not an array of elements turns the mod off.

## Web tabs

A mod can declare `"web"` in `permissions` and ship `web/index.html` with its local assets. LinkC opens
one tab for the mod. This is a separate browser environment: it does not receive `$`, LinkC's native APIs,
or a web-to-native bridge. A web interface can use React, Astryx, or another client-side library; native
mod surfaces continue to use the existing `$` API. A mod can send JSON to its own web tab with
`$.web.publish(value)`; the page cannot call back into the mod.

Build all dependencies ahead of time and put the generated HTML, JavaScript, CSS, fonts and other assets
under `web/`. Use relative asset URLs. LinkC does not install packages or run a development server. It
snapshots the bundle with the mod's code, includes it in the trust hash and size limits, and serves those
snapshot bytes. Changes to the bundle reload the mod; a repo mod needs trust again. Hidden paths,
`node_modules`, and paths escaping the mod are not supported. Remote scripts and navigation are blocked;
keep resources local. A web tab is removed when its mod is disabled, untrusted, unloaded or reloaded.

A page whose tab is left stays loaded for up to five minutes, for the last two pages left, so coming back is
quick and finds it as it was: its scroll position, its open section. Meanwhile its media is paused and does not
resume by itself, and about ten seconds after it is left all its scripts are suspended, timers and workers
included. It may be closed earlier, when memory is short, so do not count on its state.

Everything a page moves costs power for as long as it can be seen. A CSS animation that never ends makes WebKit
draw 60 times a second, and inside an SVG it repaints each time. End animations once they have said what they had
to, or give them a few `steps()`.

Right-click the tab and choose `Restart Page` when a page is blank, one flat colour or stuck: it is loaded anew, and
WebKit gets a new process to draw with. When the graphics chip freezes, linkC does the second part by itself. A page
then stays loaded, but what it drew in a `<canvas>` is gone until it draws again.

### The page in the canvas

`$.canvas.web(title)` shows the same `web/index.html` as a section of the mod canvas, under `title`, and needs
`canvas` as well as `web`. The tab stays. The canvas loads a page of its own: both get every published value, but
scroll positions and open sections are apart. The canvas can be narrow, so lay the page out for its width. A mod can
call it once, outside a render. Feature-detect `$.canvas.web` when supporting older linkC builds.

### Sending data to a web tab

Declare `web` and publish a JSON value from `register` or a callback, outside a render:

```ts
export function register($: LinkC): void {
  const publish = () => {
    try {
      $.web.publish({ feed: JSON.parse($.fs.read("progress/feed.json")) })
    } catch (e) {
      $.web.publish({ problem: e.message }) // missing, or read while it was being written
    }
  }
  publish()
  $.fs.watch("progress", publish)
}
```

This example also needs `fs:read`, and the folder must exist. Without the `catch`, one half-written file would turn
the mod off; a writer avoids it by writing another file in the folder and renaming it. In a script loaded by
`web/index.html`, listen before the document finishes loading:

```js
window.addEventListener("linkc:data", (event) => {
  console.log(event.detail) // the JSON value most recently published by this mod
})
```

LinkC retains the latest published value and delivers it after the page finishes loading, then delivers
updates as the mod publishes them; publishing the value the page already has sends nothing. While the
page cannot be seen (linkC is hidden or covered), updates wait and only the newest is delivered when it can. The event
contains a JSON snapshot in `detail`; it is state, not a reliable queue of every intermediate update. A value must serialize as JSON and be at most 512 KiB
encoded; invalid or oversized values throw. `$.web.publish` requires `web` and is forbidden in a render.
Disabling or reloading the mod discards its published state. Publishing does not give the page access to
files, network, the `$` API, or native actions. To handle actions use native mod surfaces; a web-to-native
action bridge is not provided. Publishing a path alone does not give the page access to that file.

### Local media in a web tab

A mod declaring `web` and `fs:read` can register a scoped file with `$.web.media(path)` outside a render
and publish the returned relative URL to its page. Repo mods use project-relative paths; a mod declaring
`data` can also register the absolute paths of attachments copied into its own post folder. The page can
use the URL as an `img`, `video` or `audio` source, including seeking in audio and video. The URL is an
opaque local token for this mod and does not expose a general file or network server.

Registration checks the file is a regular file in scope and recognizes PNG, JPEG, MP4/MOV/M4V,
MP3, WAV, M4A, AAC and FLAC by their contents, up to 256 MiB each. Playback also depends on the
codecs supported by WebKit. Files that change during a read are rejected; reloading the mod discards its
registrations. Bad paths, unsupported formats and oversized files throw. Feature-detect `$.web.media` when
supporting older linkC builds.

The registrations are a sliding window, and registering is never refused. What the newest published value
names (`media/…` URLs in it) is never let go, so what the page shows or plays keeps working. Besides those,
linkC keeps the last 2,000 paths the mod asked for and lets the one asked for longest ago go first. Call
`$.web.media` for every file you publish, each time you publish: a path asked for again keeps its URL, and a
path that was let go gets a new one. linkC builds from before the window refuse a 2,001st path instead.

```ts
const video = $.web.media("progress/draft.mp4")
$.web.publish({ video })
```

The [Astryx dashboard](../mods-examples/astryx-dashboard) includes its built bundle, source, and reproducible
npm build instructions. It demonstrates an interactive button without a web-to-native bridge.

## Elements

Build them with `$.ui.<Name>({ ... })`. linkC draws them in its own monospace style. There is no field for a
font or a size; colour is `tone?` or `color?`. A field that is not listed is an error.

| Element | Fields |
|---|---|
| `Text` | `text`, `tone?`, `bold?`, `color?` |
| `Meter` | `label`, `value` (0 to 1, else an error), `detail?`, `tone?`, `color?` |
| `Graph` | `label`, `points` (oldest first, each 0 to 1, at most 240, else an error), `detail?`, `tone?`, `color?` |
| `List` | `items`: `{ glyph?, running?, title, detail?, tone?, color?, onClick? }`. A glyph is at most 4 characters. `running: true` shows a moving green mark in its place. |
| `Image` | `path`, `maxHeight?` (whole rows, 1 to 100) |
| `Video` | `path`, `maxHeight?` (whole rows, 1 to 100) |
| `Audio` | `path`, `title?` (one line, shown in place of the file's name) |
| `Markdown` | `text`: headings, `-` or `*` bullets, `code` and emphasis |
| `Row`, `Column` | `children`, `tone?` |
| `Button` | `title`, `onClick`, `tone?`, `color?` |
| `Badge` | `text` (one line, 1 to 24 characters), `tone?`, `color?` |
| `Divider` | none |

- `tone` is one of `primary`, `secondary`, `tertiary`, `attention`, `error`, `success` and `working`. On a
  `Text` it colours the text, on a `List` item its title, on a `Meter` its bar and detail, on a `Graph` its
  line and detail, on a `Button` its label. Any other value throws `<Element> tone must be one of ...`.
- A `tone` on a `Row` or `Column` applies to its children, and theirs, unless a child sets its own: a
  `Column` with `tone: "error"` makes every `Text`, `Meter`, `Graph`, `Button`, `Badge` and `List` item in it red.
- `color` is `"#RRGGBB"` (either case) and nothing else: `red`, `#fff` or `#2a9d8f00` throw
  `<Element> color must be "#RRGGBB", six hex digits, not "<x>"`. It wins over `tone`, the inherited one
  included, and is drawn as given, whatever the theme. It is never passed down: `Row` and `Column` have no
  `color`.
- `Badge` is one short label in a pill: the colour (its `color`, else its `tone`, else `secondary`) fills it,
  faint, and writes the text. A text over 24 characters throws `Badge text is <n> characters, over the 24
  limit`; it is never cut. An empty one throws `Badge text must not be empty`.
- `Graph` shows how a figure went: its label, dim, then `detail`, the figure now, over a small line graph. It fills
  the width it gets, and graphs in one `Row` share it evenly. The newest point is the last one, marked with a dot.

  <img src="images/mod-graph.png" width="240" alt="Two graphs in a row, cores and memory, over a running job with its bar">

- A `Meter` whose `label` is `""` starts its bar at the left edge.

- `Image` reads a file inside what `$.fs` reaches. A mod with `data` may also show the `image` of a post it
  received. The file is read at each render, so call `$.ui.refresh()` after it changes. The picture is decoded
  again only when the file's bytes change, and the old one stays drawn until the new one is ready. Until the
  first one is, a dim `loading <name>` line shows. A missing file shows `× no image at <name>` in its place.
- `Video` plays an MP4, MOV or M4V file (H.264 or HEVC) of at most 256 MB, found the way an `Image`'s `path`
  is, and for a mod with `data` also the `video` of a post it received. linkC reads its first bytes to check
  it is a video, and AVFoundation plays it from the file: it is never read into memory. It plays at once,
  muted and looping, with a `[❚❚ pause]  [🔇 sound off]` line under it; a click on the picture or the pause
  button pauses and plays it. A click on `[🔇 sound off]` turns its sound on (`[🔊 sound on]`) and a second
  click mutes it again. Its sound is one of linkC's, one at a time: turning it on pauses a playing `Audio` and
  mutes any other video, and starting an `Audio` mutes it. A redraw of the same file does not start it again
  and keeps its sound on or off: it is the same video while its path, size, inode and modification time stay
  the same, and a file that is rewritten starts from the beginning, muted. A file that is
  missing, not a video, too big or unplayable shows `× <reason>` in its place, such as `× no video at
  <name>` or `× <name> is not an MP4, MOV or M4V video`.
- `Audio` plays an MP3, WAV, M4A, AAC or FLAC file of at most 256 MB, found the way an `Image`'s `path` is,
  and for a mod with `data` also the `audio` of a post it received. linkC reads its first bytes to check it is
  audio (ID3 or an MPEG frame, `RIFF`…`WAVE`, an `M4A ` `ftyp` box, `fLaC`), and AVFoundation plays it from
  the file. It is one line, `[▶] <title>  0:12/1:40  ████░░░░`: the button plays and pauses, and a click on
  the bar seeks there. It never plays by itself, and one sound plays at a time across linkC: starting one
  pauses the `Audio` that was playing and mutes a `Video` whose sound is on. A redraw of the same file keeps its place, and a file shown again within a
  while starts where it was left; a file that is rewritten starts from the beginning. A file that is missing,
  not audio, too big or unplayable shows `× <reason>` in its place, such as `× no audio at <name>` or
  `× <name> is not an MP3, WAV, M4A, AAC or FLAC file`.
- A bottom-bar widget is one line: only `Text`, `Meter`, `Button`, `Badge` and `Row` of those. Each widget has a slot
  of its own, left of linkC's counts, at most 40 characters wide; a longer line is cut with `…`, and what
  cannot be cut (a meter, a button) is clipped at the slot's edge. linkC's own items come first: the focus
  badge, the counts and the inspector toggle never shrink, and an error or a toast takes its room before
  widgets do. The key hints take what is left and drop from the end.
- A line in the top bar (`$.bar.top`) holds the same elements as a bottom-bar widget. A click on it, outside a button
  of its own, opens the mod's tab, and that tab is in the tab strip only while it is open or in a split. In a narrow
  window the line keeps its place before linkC's network figures do, and goes when the processor and the memory do not
  fit beside it. Pad numbers to their widest, so that nothing moves when they change. Feature-detect `$.bar.top` when
  supporting older linkC builds.
- Limits: 1000 elements a render (each list row counts), nesting at most 12 deep. `Text` is at most 4000
  characters, `Markdown` 20,000. Other strings are one line of at most 200 characters, and longer ones are
  cut with `…`.

## Events

`$.events.on(name, fn)` needs `events`. `fn` gets a plain copy of the payload.

| Event | Payload |
|---|---|
| `session.started`, `session.ended` | `{ id, agent, title, project }` |
| `session.working`, `session.idle`, `session.waiting` | the same, plus `since` (ISO time, UTC) |
| `limit.hit`, `limit.cleared` | `{ agent, window, resetsAt }` (`window` is a quota pool name or `null`) |
| `project.selected` | `{ path }` |
| `task.delegated`, `task.done` | Accepted as names. linkC does not send them yet. |

- `agent` is the agent's id, such as `codex` or `agy`. `project` is the folder the session works in.
- `session.waiting` means the session needs you: a permission, a finished turn, an error.
- An unknown name throws `unknown event "<x>"`.
- A user mod hears every event. A repo mod hears only events whose project is exactly its own, and those of
  sessions linkC started for the project in a git worktree. A session in a subfolder of the project is a different
  project.
- Events reach a mod one at a time, in order, after the change that caused them. A mod keeps at most 256 waiting.

## Agent posts

An agent sends data to a mod that declares `data` with the `linkc_mod_post` tool:

```json
{
  "mod": "progress",
  "data": { "step": "retest boo-louder", "pct": 0.4 },
  "image": "progress/sheet-01.png"
}
```

- `mod` is the mod's name. linkC looks among the calling project's repo mods first, then among your user mods.
  Another project's repo mod is never reached.
- `data` is any JSON, at most 64 KB. `image` is optional: a PNG or JPEG, a path in the project or an absolute
  one, at most 8 MB, checked by its first bytes. `video` is optional too: an MP4, MOV or M4V, given the same
  way, at most 64 MB, checked by its `ftyp` box. `audio` is optional as well: an MP3, WAV, M4A, AAC or FLAC,
  given the same way, at most 64 MB, checked by its first bytes. linkC copies each into the mod's post folder.
- The mod gets `{ data, image?, video?, audio?, from: { agent, sessionId? }, at }`. `image`, `video` and
  `audio` are the paths of linkC's copies: give them to `$.ui.Image`, `$.ui.Video` and `$.ui.Audio`. `at` is an
  ISO time, UTC.
- linkC keeps the newest 50 posts of each mod, and the pictures, videos and audio those posts name. An older
  path can show `× no image at <name>`, `× no video at <name>` or `× no audio at <name>`.
- The tool fails, and says why, when the mod is unknown, not trusted, off, failed, without `data`, or when the
  data, the image, the video or the audio is too big, missing or not what it says.
- Only a mod that is on gets posts. Posts that were there when the mod started are not replayed: read
  `$.data.latest()` in `register` to draw them.
- `data` is whatever the agent sent. Check its shape before you use it, because a render that throws turns the
  mod off. Tell the agents the mod's name and what to post, for example in the repo's `AGENTS.md`.

## Themes

`$.theme.define(spec)` needs `theme` and is for user mods only. A defined theme is listed in **Settings > General**, under Theme.

```ts
$.theme.define({
  name: "dusk",
  palette: {
    background: "#14161b", raised: "#1c1f26", hover: "#252932", hairline: "#2f3440",
    textPrimary: "#e6e8ee", textSecondary: "#a9afbd", textTertiary: "#6f7686",
    focus: "#7aa2f7", attention: "#e0af68", working: "#7dcfff", success: "#9ece6a", error: "#f7768e",
  },
  glyphs: { working: "●", idle: "○", needsYou: "◉", shell: ">" }, // optional
})
```

Rules, each refused with an error at the call (`$.theme.define: palette.focus must be "#rrggbb"` and the like):

- All 12 palette entries are required, each a `"#rrggbb"` string. An unknown key is refused.
- The name is required and may not contain `/`. A mod may not define the same name twice, and may define at most 16 themes.
- Each glyph is optional, and must be one narrow character: no emoji, nothing two cells wide.
- A repo mod that declares `theme` does not load at all; it is listed with the error before linkC asks you to trust it.

One theme is active at a time; the choice is saved. The whole panel, torn-off windows and terminal backgrounds recolor live, also when the theme's mod reloads. Board, note and agent colors keep linkC's own. Window chrome follows the background: dark when white text reads better on it, light otherwise. Terminal text colors are not themed, so a light background suits terminals poorly.

When the chosen theme's mod is off or failed, Settings > General says so under Theme and linkC draws its own palette until the theme is back.

## Hot reload

Saving `mod.json`, a `.ts` file, or a bundled web asset reloads the mod about 300 ms later: `unregister` runs, everything the mod
registered is dropped, and `register` runs again in a fresh context. Other files outside the web bundle (a README, JSON, pictures) reload nothing. A repo mod asks to be trusted again after each reload.

## Failing loud

A mod turns off, and linkC says why, when any of these happens:

- it fails to load or to transform;
- `register`, a handler, a command, a click, a render or a promise callback throws;
- a promise is rejected and nothing catches it. The message is `uncaught (in promise): <message>`;
- a render returns something that is not an array of elements;
- a call runs longer than 250 ms (a load, `register`, a handler, a command, a click, a watch callback, the
  callbacks of a settled promise; all the renders of one pass share one 250 ms).

The message is `mod <name>: <message> (<file>:<line>)`. It shows in the error strip (and as a macOS
notification when the panel is hidden), goes to the system log, and stays in **Settings > Mods** as the last
error. `unregister` does not run for a mod that failed. A broken `mod.json` or unreadable code in a repo mod
you have not trusted is listed and logged, but not shown as a message.

To read the log: `/usr/bin/log stream --predicate 'eventMessage CONTAINS "linkC"'`.

If a mod shows `on` but nothing appears, check these:

1. The right project is selected (a repo mod shows only for its project).
2. `render` returned `[]`.
3. A handler forgot `$.ui.refresh()`.

## Examples

Both are in [`mods-examples/`](../mods-examples). Each has `mod.json`, `index.ts`, `linkc.d.ts`, `tsconfig.json`
and a README that says how to install it.

- **`session-sounds`** (permission `events`). Plays `Glass` on `session.waiting` and `Basso` on `limit.hit`.
- **`progress`** (permissions `tab`, `data`). A tab that shows the latest post: `data.step` as text, `data.pct`
  as a meter, and the post's `image`. Before any post it says "waiting for the agent's first post".

Check them with `linkc mod check mods-examples/progress`.
