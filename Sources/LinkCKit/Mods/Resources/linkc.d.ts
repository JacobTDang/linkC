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
  | "theme"
  | "open"
  | "net"
  | "exec"

/** How a message or a piece of text reads. */
type LinkCTone = "primary" | "secondary" | "tertiary" | "attention" | "error" | "success"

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
// own style: there is no field for a font, a size or a color beyond `tone`. A field not listed here is an
// error. Strings longer than one line (200 characters) are cut, except Text (4000) and Markdown (20000).

interface LinkCTextFields {
  text: string
  tone?: LinkCTone
  bold?: boolean
}

interface LinkCMeterFields {
  label: string
  /** From 0 to 1; any other number is an error. */
  value: number
  detail?: string
}

interface LinkCListItem {
  /** At most 4 characters. */
  glyph?: string
  title: string
  detail?: string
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
}

interface LinkCColumnFields {
  children: LinkCElement[]
}

interface LinkCButtonFields {
  title: string
  onClick: () => void
}

interface LinkCText extends LinkCTextFields {
  readonly type: "Text"
}

interface LinkCMeter extends LinkCMeterFields {
  readonly type: "Meter"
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

interface LinkCDivider {
  readonly type: "Divider"
}

type LinkCElement =
  | LinkCText
  | LinkCMeter
  | LinkCList
  | LinkCImage
  | LinkCVideo
  | LinkCAudio
  | LinkCMarkdown
  | LinkCRow
  | LinkCColumn
  | LinkCButton
  | LinkCDivider

/** A row of one-line elements only. */
interface LinkCInlineRow extends LinkCRow {
  children: LinkCInlineElement[]
}

/** What a bottom-bar widget may hold: one line, so Text, Meter, Button and Row of those. */
type LinkCInlineElement = LinkCText | LinkCMeter | LinkCButton | LinkCInlineRow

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

interface LinkCSession {
  id: string
  agent: string
  title: string
  project: string
  state: LinkCSessionState
  /** ISO 8601 time, in UTC, of the last change of state. */
  since: string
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
  }

  tab: {
    /** Needs `tab`. A tab beside "board". */
    add(id: string, title: string, render: () => LinkCElement[]): void
  }

  inspector: {
    /** Needs `inspector`. A section of the right column, below the built-in ones. */
    section(id: string, title: string, render: () => LinkCElement[]): void
  }

  sidebar: {
    /** Needs `sidebar`. A block of the left column, under the project's rows. */
    section(id: string, title: string, render: () => LinkCElement[]): void
  }

  bar: {
    /** Needs `bar`. One line in the bottom bar. */
    widget(id: string, render: () => LinkCInlineElement[]): void
  }

  ui: {
    /** Draws the mod again soon. Not allowed inside a render. */
    refresh(): void
    Text(fields: LinkCTextFields): LinkCText
    Meter(fields: LinkCMeterFields): LinkCMeter
    List(fields: LinkCListFields): LinkCList
    Image(fields: LinkCImageFields): LinkCImage
    Video(fields: LinkCVideoFields): LinkCVideo
    Audio(fields: LinkCAudioFields): LinkCAudio
    Markdown(fields: LinkCMarkdownFields): LinkCMarkdown
    Row(fields: { children: LinkCInlineElement[] }): LinkCInlineRow
    Row(fields: LinkCRowFields): LinkCRow
    Column(fields: LinkCColumnFields): LinkCColumn
    Button(fields: LinkCButtonFields): LinkCButton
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
