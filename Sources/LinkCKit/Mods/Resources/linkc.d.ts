// linkc.d.ts: the types of the `$` that linkC hands to a mod's register().
//
// `linkc mod new` writes this file into a new mod. It describes what linkC does; linkC never reads it.
// Types are stripped before a mod runs and nothing checks them there, so run `tsc -p .` in the mod
// folder (or open it in an editor) to have them checked.
//
// Everything here is global, so `$: LinkC` needs no import. The types are all named LinkC<Something>.

// ---- Names ----

/** What a mod lists in mod.json. A call without its permission throws and turns the mod off. */
type LinkCPermission =
  | "tab"
  | "inspector"
  | "sidebar"
  | "bar"
  | "events"
  | "commands"
  | "fs:read"
  | "data"
  | "sessions"
  | "sessions:send"
  | "sessions:label"
  | "theme"
  | "canvas"
  | "web"
  | "open"
  | "net"
  | "exec"

/** How a message or an element reads. */
type LinkCTone = "primary" | "secondary" | "tertiary" | "attention" | "error" | "success" | "working"

/** A colour of the mod's own: "#RRGGBB" only, anything else is an error. Drawn as given, whatever the theme. */
type LinkCColor = string

/** The macOS system sounds `$.sound` plays. */
type LinkCSound =
  | "Basso"
  | "Blow"
  | "Bottle"
  | "Frog"
  | "Funk"
  | "Glass"
  | "Hero"
  | "Morse"
  | "Ping"
  | "Pop"
  | "Purr"
  | "Sosumi"
  | "Submarine"
  | "Tink"

// ---- Elements ----

// Each element is built with $.ui.<Name>(fields) and returned from a render function. linkC draws it in its
// own style: there is no field for a font or a size, and colour is `tone` or `color`. A field not listed here
// is an error. Strings longer than one line (200 characters) are cut, except Text (4000) and Markdown (20000).
//
// A `tone` set on a Row or Column applies to its children (and their children) unless a child sets its own.
// `color` wins over `tone`, and is never passed down.

interface LinkCTextFields {
  text: string
  tone?: LinkCTone
  bold?: boolean
  color?: LinkCColor
}

interface LinkCMeterFields {
  /** With `""` the bar starts at the left edge (a linkC from before December 27, 2026 leaves 8 cells). */
  label: string
  /** From 0 to 1; any other number is an error. */
  value: number
  detail?: string
  /** Fills the bar and writes the detail. */
  tone?: LinkCTone
  color?: LinkCColor
}

/**
 * How a figure went over time. Graphs in one Row share its width evenly. A linkC from before December 27, 2026 has
 * no Graph: test `typeof $.ui.Graph === "function"`.
 */
interface LinkCGraphFields {
  label: string
  /** The figure now, under the label. */
  detail?: string
  /** Oldest first, each from 0 to 1, at most 240. Any other number is an error. */
  points: number[]
  /** Colours the line and the area under it, and writes the detail. */
  tone?: LinkCTone
  color?: LinkCColor
}

interface LinkCListItem {
  /** At most 4 characters. */
  glyph?: string
  /**
   * Shows linkC's moving green mark in the glyph's place: something works on this now. It came with `Graph`: an older
   * linkC refuses the field.
   */
  running?: boolean
  title: string
  detail?: string
  /** Writes the title. */
  tone?: LinkCTone
  color?: LinkCColor
  onClick?: () => void
}

interface LinkCListFields {
  items: LinkCListItem[]
}

interface LinkCImageFields {
  /**
   * A file inside what `$.fs` reaches (a repo mod: its project; a user mod: its own folder). A mod with
   * `data` may also show the `image` of a post it received. Needs no `fs:read`.
   */
  path: string
  /** Whole rows, 1 to 100. */
  maxHeight?: number
}

interface LinkCVideoFields {
  /**
   * An MP4, MOV or M4V file (H.264 or HEVC), at most 256 MB, found like an `Image`'s `path`. A mod with
   * `data` may also show the `video` of a post it received. It plays muted and looping; a click pauses it.
   */
  path: string
  /** Whole rows, 1 to 100. */
  maxHeight?: number
}

interface LinkCAudioFields {
  /**
   * An MP3, WAV, M4A, AAC or FLAC file, at most 256 MB, found like an `Image`'s `path`. A mod with `data` may
   * also play the `audio` of a post it received. One line: play/pause, the time and a bar that seeks on click.
   * It plays only when clicked, and one audio element plays at a time across linkC.
   */
  path: string
  /** Shown in place of the file's name; one line. */
  title?: string
}

interface LinkCMarkdownFields {
  /** Headings, `-` or `*` bullets, `code` and emphasis. */
  text: string
}

interface LinkCRowFields {
  children: LinkCElement[]
  /** The tone of every child that sets none. */
  tone?: LinkCTone
}

interface LinkCColumnFields {
  children: LinkCElement[]
  /** The tone of every child that sets none. */
  tone?: LinkCTone
}

interface LinkCButtonFields {
  title: string
  onClick: () => void
  tone?: LinkCTone
  color?: LinkCColor
}

interface LinkCBadgeFields {
  /** One line, 1 to 24 characters: longer is an error, never cut. */
  text: string
  tone?: LinkCTone
  color?: LinkCColor
}

interface LinkCText extends LinkCTextFields {
  readonly type: "Text"
}

interface LinkCMeter extends LinkCMeterFields {
  readonly type: "Meter"
}

interface LinkCGraph extends LinkCGraphFields {
  readonly type: "Graph"
}

interface LinkCList extends LinkCListFields {
  readonly type: "List"
}

interface LinkCImage extends LinkCImageFields {
  readonly type: "Image"
}

interface LinkCVideo extends LinkCVideoFields {
  readonly type: "Video"
}

interface LinkCAudio extends LinkCAudioFields {
  readonly type: "Audio"
}

interface LinkCMarkdown extends LinkCMarkdownFields {
  readonly type: "Markdown"
}

interface LinkCRow extends LinkCRowFields {
  readonly type: "Row"
}

interface LinkCColumn extends LinkCColumnFields {
  readonly type: "Column"
}

interface LinkCButton extends LinkCButtonFields {
  readonly type: "Button"
}

interface LinkCBadge extends LinkCBadgeFields {
  readonly type: "Badge"
}

interface LinkCDivider {
  readonly type: "Divider"
}

type LinkCElement =
  | LinkCText
  | LinkCMeter
  | LinkCGraph
  | LinkCList
  | LinkCImage
  | LinkCVideo
  | LinkCAudio
  | LinkCMarkdown
  | LinkCRow
  | LinkCColumn
  | LinkCButton
  | LinkCBadge
  | LinkCDivider

/** A row of one-line elements only. */
interface LinkCInlineRow extends LinkCRow {
  children: LinkCInlineElement[]
}

/** What a line in the top or bottom bar may hold: one line, so Text, Meter, Button, Badge and Row of those. */
type LinkCInlineElement = LinkCText | LinkCMeter | LinkCButton | LinkCBadge | LinkCInlineRow

// ---- What a mod receives ----

/** A session, in an event. */
interface LinkCSessionInfo {
  id: string
  /** The agent's name, such as "codex" or "agy". */
  agent: string
  title: string
  /** The folder the session works in. */
  project: string
}

/** A session that changed what it is doing. */
interface LinkCSessionStateInfo extends LinkCSessionInfo {
  /** ISO 8601 time, in UTC, to the second. */
  since: string
}

interface LinkCLimitInfo {
  agent: string
  /** The agent's quota pool, when it has pools; null when it has none. */
  window: string | null
  /** ISO 8601 time, in UTC, to the second. */
  resetsAt: string
}

/** The events `$.events.on` hears, with what each hands the handler. Needs `events`. */
interface LinkCEvents {
  "session.started": LinkCSessionInfo
  "session.ended": LinkCSessionInfo
  "session.working": LinkCSessionStateInfo
  "session.idle": LinkCSessionStateInfo
  /** A session needs you: a permission, a finished turn, an error. */
  "session.waiting": LinkCSessionStateInfo
  "limit.hit": LinkCLimitInfo
  "limit.cleared": LinkCLimitInfo
  "project.selected": { path: string }
  /** Accepted by `$.events.on`, but linkC does not send these yet. */
  "task.delegated": unknown
  "task.done": unknown
}

/** One thing an agent sent with the `linkc_mod_post` tool. */
interface LinkCPostSender {
  agent: string
  sessionId?: string
}

interface LinkCPost {
  /** Whatever the agent sent: any JSON, so check its shape before you use it. */
  data: unknown
  /** The path of linkC's copy of the posted picture: hand it to `$.ui.Image`. */
  image?: string
  /** The path of linkC's copy of the posted video: hand it to `$.ui.Video`. */
  video?: string
  /** The path of linkC's copy of the posted audio: hand it to `$.ui.Audio`. */
  audio?: string
  from: LinkCPostSender
  /** ISO 8601 time, in UTC, to the second. */
  at: string
}

type LinkCSessionState = "working" | "waiting" | "idle" | "ended"

/** An orchestrator starts managers, a manager starts workers, a worker carries out one task. */
type LinkCSessionRole = "orchestrator" | "manager" | "worker"

interface LinkCSession {
  id: string
  agent: string
  title: string
  project: string
  state: LinkCSessionState
  /** ISO 8601 time, in UTC, of the last change of state. */
  since: string
  /** linkC started the session to carry a delegated task, as a manager or a worker. */
  worker: boolean
  /** What it is for: the user's own label, else what linkC started it as. null when it has neither. */
  role: LinkCSessionRole | null
  /**
   * The id of the session that delegated the work linkC started this one for. It stays when the task has ended. null
   * when none is known, or when the mod may not see that session.
   */
  parent: string | null
  /**
   * The subagents it runs now, as its agent's own files record them. null when linkC cannot tell for this session (it
   * does not read this agent's files for them, or has not yet), which is not the same as none.
   */
  subagents: LinkCSubagent[] | null
  /** The task delegated through linkC that it is carrying out, or null: none, or the project's inbox can't be read. */
  task: LinkCSessionTask | null
}

/** A subagent a session runs now. Its parent is the session it is listed under. */
interface LinkCSubagent {
  id: string
  /** The name it goes by, when its agent gave it one. */
  name: string | null
  /** What it was started for. */
  title: string
  /** Its agent type or role, such as "cinematographer". */
  type: string | null
  /** The step it is on. */
  step: string | null
  /** ISO 8601 time, in UTC, it was started. */
  since: string
  /** ISO 8601 time, in UTC, its own transcript was last written. */
  activeAt: string | null
}

/** A delegated task, and who delegated it. */
interface LinkCSessionTask {
  id: string
  /** The first line of its brief. */
  title: string
  state: "delivered" | "started"
  /** ISO 8601 time, in UTC, it was started, or delivered. */
  since: string
  /** `sessionId` is null when it is not known, or is a session this mod may not see. */
  from: { agent: string; sessionId: string | null }
}

interface LinkCFsEntry {
  name: string
  isDirectory: boolean
  size: number
}

// ---- Connectors ----

/** What `$.http.fetch` sends. `body` is text: JSON.stringify an object first. A GET or HEAD has no body. */
interface LinkCFetchOptions {
  method?: "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE"
  headers?: { [name: string]: string }
  body?: string
}

/** What came back. Any status settles the promise; only a failure to get an answer rejects it. */
interface LinkCFetchResponse {
  status: number
  /** Names in lowercase. */
  headers: { [name: string]: string }
  text: string
}

/** How a program `$.exec` ran ended. */
interface LinkCExecResult {
  code: number
  stdout: string
  stderr: string
}

// ---- Commands and themes ----

interface LinkCCommand {
  /** Unique within the mod. */
  id: string
  /** What the command is called in the prompt bar (type `>` in it). */
  title: string
  /** Such as "opt+shift+p": needs cmd, ctrl or opt. Works while linkC is focused. A clash throws. */
  shortcut?: string
  run: () => void
}

interface LinkCPalette {
  /** Every color is "#rrggbb". */
  background: string
  raised: string
  hover: string
  hairline: string
  textPrimary: string
  textSecondary: string
  textTertiary: string
  focus: string
  attention: string
  working: string
  success: string
  error: string
}

interface LinkCGlyphs {
  working?: string
  idle?: string
  needsYou?: string
  shell?: string
}

interface LinkCThemeSpec {
  name: string
  palette: LinkCPalette
  glyphs?: LinkCGlyphs
}

// ---- The $ object ----

/**
 * The `$` that register receives. Every call can throw: bad arguments, a missing file, a missing
 * permission. An uncaught throw turns the mod off and shows `mod <name>: <message> (<file>:<line>)`.
 */
interface LinkC {
  /** Send a JSON snapshot (up to 512 KiB) to this mod's web tab. Requires `web`; not allowed in a render. */
  web: {
    publish(value: unknown): void
    /** Register a scoped image or video for this mod's web tab. Needs `web` and `fs:read`. */
    media(path: string): string
  }
  /** Shows a message in the hint bar, as `mod <name>: <text>`: one line, 200 characters. Three in ten seconds. Not allowed inside a render. */
  toast(text: string, tone?: LinkCTone): void
  /** Plays a macOS system sound. Three in ten seconds. Not allowed inside a render. */
  sound(name: LinkCSound): void
  /** Needs `open`. An http(s) link, a file or folder `$.fs` reaches that opening cannot run, or `app:<bundle id>`. Works only while a click or a command runs. Opens only with an app in /Applications, /System/Applications, ~/Applications or /System/Library/CoreServices. Not allowed inside a render. */
  open(target: string): void
  /** Needs `exec`, and an entry of mod.json's "exec" list for `command` whose "args" rules match `args` ("*" one argument, a last "**" the rest; a bare entry any). `args` is the argument array; no shell. The environment is only PATH, HOME, USER, LOGNAME, SHELL, TMPDIR, LANG, LC_* and TERM=dumb. 60 s, 2 MB of output a stream, 2 at once. Not allowed inside a render. */
  exec(command: string, args?: string[]): Promise<LinkCExecResult>

  http: {
    /** Needs `net`, and the host in mod.json's "net" list, exactly. https on port 443 only, redirects too. 30 s, 5 MB, 4 at once. Not allowed inside a render. */
    fetch(url: string, options?: LinkCFetchOptions): Promise<LinkCFetchResponse>
  }

  store: {
    /** `undefined` for a key never set. */
    get<T = unknown>(key: string): T | undefined
    /** JSON only: 256 KB a key, 1 MB a mod. Draws the mod again. */
    set(key: string, value: unknown): void
  }

  events: {
    /** Needs `events`. */
    on<E extends keyof LinkCEvents>(name: E, fn: (payload: LinkCEvents[E]) => void): void
  }

  command: {
    /** Needs `commands`. */
    add(spec: LinkCCommand): void
  }

  data: {
    /** Needs `data`. Called once with each post an agent sends, oldest first. Does not draw by itself. */
    on(fn: (post: LinkCPost) => void): void
    /** Needs `data`. The newest post, or null: call it in register to draw what came before the mod started. */
    latest(): LinkCPost | null
  }

  session: {
    /** Needs `sessions`. A repo mod sees only its own project's sessions. */
    list(): LinkCSession[]
    /** Needs `sessions:send`. Queues 1 to 4000 characters for a session, as a note from the mod. */
    send(id: string, text: string): void
    /**
     * Needs `sessions:label`. Shows a badge on the session's row in the project tree, in place of this mod's
     * earlier one. The label goes away when the mod is turned off or reloaded: set it again in register
     * (keep what you need in `$.store`). An unknown session throws. Not allowed inside a render.
     */
    label(id: string, label: LinkCBadgeFields): void
    /** Needs `sessions:label`. Takes this mod's label off the session. An unknown session throws. Not allowed inside a render. */
    unlabel(id: string): void
  }

  tab: {
    /** Needs `tab`. A tab beside "board". */
    add(id: string, title: string, render: () => LinkCElement[]): void
  }

  inspector: {
    /** Needs `inspector`. A section of the inspector, below the built-in ones. */
    section(id: string, title: string, render: () => LinkCElement[]): void
  }

  sidebar: {
    /** Needs `sidebar`. A block of the left column, under the project's rows. */
    section(id: string, title: string, render: () => LinkCElement[]): void
  }

  canvas: {
    /** Needs `canvas`. A section of the mod canvas, the right column. Sections stack, each with an even share. */
    section(id: string, title: string, render: () => LinkCElement[]): void
    /** Needs `canvas` and `web`. Shows the mod's `web/index.html` as a section of the canvas, beside its tab: once a mod. Not allowed inside a render. */
    web(title: string): void
  }

  bar: {
    /** Needs `bar`. One line in the bottom bar. */
    widget(id: string, render: () => LinkCInlineElement[]): void
    /** Needs `bar`. One line in the bar at the top, beside this Mac's figures. A click on it opens the mod's tab. */
    top(id: string, render: () => LinkCInlineElement[]): void
  }

  ui: {
    /** Draws the mod again soon. Not allowed inside a render. */
    refresh(): void
    Text(fields: LinkCTextFields): LinkCText
    Meter(fields: LinkCMeterFields): LinkCMeter
    Graph(fields: LinkCGraphFields): LinkCGraph
    List(fields: LinkCListFields): LinkCList
    Image(fields: LinkCImageFields): LinkCImage
    Video(fields: LinkCVideoFields): LinkCVideo
    Audio(fields: LinkCAudioFields): LinkCAudio
    Markdown(fields: LinkCMarkdownFields): LinkCMarkdown
    Row(fields: { children: LinkCInlineElement[] }): LinkCInlineRow
    Row(fields: LinkCRowFields): LinkCRow
    Column(fields: LinkCColumnFields): LinkCColumn
    Button(fields: LinkCButtonFields): LinkCButton
    Badge(fields: LinkCBadgeFields): LinkCBadge
    Divider(): LinkCDivider
  }

  fs: {
    /** Needs `fs:read`. UTF-8 text, at most 2 MB. A repo mod reads its project, a user mod its own folder. */
    read(path: string): string
    /** Needs `fs:read`. Sorted by name, at most 5000 entries. */
    list(path: string): LinkCFsEntry[]
    /** Needs `fs:read`. A folder only, recursive; `fn` runs after changes and does not draw by itself. At most 8. */
    watch(path: string, fn: () => void): void
  }

  theme: {
    /** Needs `theme`, and a user mod: a repo mod that declares `theme` does not load. At most 16 per mod. Listed in Settings > General, under Theme. Not allowed inside a render. */
    define(spec: LinkCThemeSpec): void
  }
}

// ---- A mod ----

/** What a mod's index.ts exports. */
interface LinkCModule {
  register($: LinkC): void
  /** Called before the mod is dropped or loaded again; not after it failed. */
  unregister?(): void
}

/** `console` writes to the system log, tagged with the mod. */
declare const console: {
  log(...values: unknown[]): void
  info(...values: unknown[]): void
  warn(...values: unknown[]): void
  error(...values: unknown[]): void
  debug(...values: unknown[]): void
}
