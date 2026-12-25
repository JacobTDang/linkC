import Foundation
import Observation

/// linkC's own settings — UserDefaults-backed, distinct from claude's config (which linkC
/// reads but never owns; see `SettingsComposer` for that side). Launch-at-login is
/// deliberately absent: `SMAppService` is the system's source of truth for it, and caching
/// it here would drift the moment the user edits Login Items in System Settings.
@MainActor
@Observable
public final class AppPreferences {
    /// Preset global shortcuts — a curated few rather than a custom recorder. Key codes and
    /// modifier masks are Carbon's (raw values, so this file needs no Carbon import).
    public enum HotKeyPreset: String, CaseIterable, Sendable, Identifiable {
        case none
        case optionSpace
        case controlOptionSpace
        case commandShiftL
        case commandOptionC

        public var id: String { rawValue }

        public var label: String {
            switch self {
            case .none: return "None"
            case .optionSpace: return "⌥ Space"
            case .controlOptionSpace: return "⌃⌥ Space"
            case .commandShiftL: return "⇧⌘ L"
            case .commandOptionC: return "⌥⌘ C"
            }
        }

        /// Carbon virtual key code (kVK_Space = 49, kVK_ANSI_L = 37, kVK_ANSI_C = 8).
        public var keyCode: UInt32? {
            switch self {
            case .none: return nil
            case .optionSpace, .controlOptionSpace: return 49
            case .commandShiftL: return 37
            case .commandOptionC: return 8
            }
        }

        /// Carbon modifier mask (cmdKey 0x100, shiftKey 0x200, optionKey 0x800, controlKey 0x1000).
        public var carbonModifiers: UInt32? {
            switch self {
            case .none: return nil
            case .optionSpace: return 0x800
            case .controlOptionSpace: return 0x1000 | 0x800
            case .commandShiftL: return 0x100 | 0x200
            case .commandOptionC: return 0x100 | 0x800
            }
        }
    }

    private enum Keys {
        static let hotKey = "hotKeyPreset"
        static let leftColumnCollapsed = "leftColumnCollapsed"
        static let browserRepositories = "browserRepositories"
        static let linkCApps = "linkCApps"
        static let linkCAppsUnreadable = "linkCApps.unreadable"
        static let discordProjects = "discordWebhookProjects"
        static let discordProjectsUnreadable = "discordWebhookProjects.unreadable"
        static let showsInspector = "showsInspector"
        static let selectedTheme = "selectedTheme"
        static let settingsCategory = "settingsCategory"
        static let inspectorSide = "inspectorSide"
        static let showsCanvas = "showsCanvas"
        static let canvasWidth = "canvasWidth"
        static let leftWidth = "leftColumnWidth"
        static let showsSystemBar = "showsSystemBar"
        static let startsToolServersOnFirstUse = "startsToolServersOnFirstUse"
        static let switchedOffToolServers = "switchedOffToolServers"
        static let leftSectionOrder = "leftSectionOrder"
        static let hiddenLeftSections = "hiddenLeftSections"
        static let boardProjects = "boardProjects"
        static let boardProjectsUnreadable = "boardProjects.unreadable"
    }

    public var hotKeyPreset: HotKeyPreset {
        didSet { defaults.set(hotKeyPreset.rawValue, forKey: Keys.hotKey) }
    }

    /// The left column is folded away (`«`); `»` brings it back. Remembered across launches.
    public var leftColumnCollapsed: Bool {
        didSet { defaults.set(leftColumnCollapsed, forKey: Keys.leftColumnCollapsed) }
    }

    /// The repository roots the user added a Browser to from the `+` menu. Kept until its tab is closed.
    public private(set) var browserRepositories: Set<String> {
        didSet { defaults.set(browserRepositories.sorted(), forKey: Keys.browserRepositories) }
    }

    public func browserAdded(repository root: String) -> Bool {
        browserRepositories.contains(root)
    }

    public func setBrowserAdded(_ added: Bool, repository root: String) {
        if added { browserRepositories.insert(root) } else { browserRepositories.remove(root) }
    }

    /// Tier → model per agent. Backed by `models.json`, not UserDefaults: `linkc-mcp` is a
    /// separate process with its own defaults domain and needs to read the same mapping.
    public var agentModels: AgentModelSettings {
        didSet {
            switch modelStore.save(agentModels) {
            case .success:
                modelsSaveRefusal = nil
                codeGraphProblem = nil   // the save wrote the setting over a value that was not true or false
            case .failure(let refusal):
                modelsSaveRefusal = refusal.description
            }
        }
    }

    /// Why the last `agentModels` write to `models.json` was refused, or nil if the last write
    /// (if any) succeeded. Settings surfaces this so a refused edit doesn't just vanish silently.
    public private(set) var modelsSaveRefusal: String?

    /// What is wrong with the Code graph setting in `models.json`, found when the settings loaded: Settings shows
    /// it under the row. Nil once a save has written the setting over it.
    public private(set) var codeGraphProblem: String?

    /// Apps registered in Settings > Apps, available in every project. JSON in UserDefaults: only
    /// the app reads them.
    public var linkCApps: [LinkCAppSetting] {
        didSet {
            do {
                defaults.set(try JSONEncoder().encode(linkCApps), forKey: Keys.linkCApps)
            } catch {
                NSLog("[linkC] the Settings apps could not be saved — %@", String(describing: error))
            }
        }
    }

    /// The project folders (canonical) that have a Discord webhook of their own. The URLs are secrets
    /// and live only in the Keychain (`DiscordWebhooks`).
    public var discordProjects: [String] {
        didSet { defaults.set(discordProjects, forKey: Keys.discordProjects) }
    }

    /// The inspector beside the center. One switch for every agent; the old per-agent column choices
    /// are not carried over.
    public var showsInspector: Bool {
        didSet { defaults.set(showsInspector, forKey: Keys.showsInspector) }
    }

    /// The id (`ModTheme.id`) of the theme a mod defined that the user picked in Settings; nil is linkC's own.
    /// What it names may not be defined right now (its mod is off): `ThemeChoice` says so.
    public var selectedTheme: String? {
        didSet {
            if let selectedTheme {
                defaults.set(selectedTheme, forKey: Keys.selectedTheme)
            } else {
                defaults.removeObject(forKey: Keys.selectedTheme)
            }
        }
    }

    /// The Settings page shown last; Settings opens on it again.
    public var settingsCategory: SettingsCategory {
        didSet { defaults.set(settingsCategory.rawValue, forKey: Keys.settingsCategory) }
    }

    /// Where the inspector's sections go: the left column under the tree (beside a mod canvas on the right),
    /// or the right column as before.
    public var inspectorSide: InspectorSide {
        didSet { defaults.set(inspectorSide.rawValue, forKey: Keys.inspectorSide) }
    }

    /// The mod canvas on the right, while the inspector is on the left.
    public var showsCanvas: Bool {
        didSet { defaults.set(showsCanvas, forKey: Keys.showsCanvas) }
    }

    /// The line across the top of the panel: the Mac's processor, memory and network, and linkC's own share.
    public var showsSystemBar: Bool {
        didSet { defaults.set(showsSystemBar, forKey: Keys.showsSystemBar) }
    }

    /// A Claude session's own tool servers start at their first call instead of with the session. On from the start:
    /// each session runs a copy of every server, and most are never called.
    public var startsToolServersOnFirstUse: Bool {
        didSet { defaults.set(startsToolServersOnFirstUse, forKey: Keys.startsToolServersOnFirstUse) }
    }

    /// The user's tool servers that new and restarted sessions start without, by name.
    public var switchedOffToolServers: Set<String> {
        didSet { defaults.set(switchedOffToolServers.sorted(), forKey: Keys.switchedOffToolServers) }
    }

    /// The canvas's width as last dragged; `ShellLayout.columns` draws it narrower where there is less room.
    public var canvasWidth: CGFloat {
        didSet { defaults.set(Double(canvasWidth), forKey: Keys.canvasWidth) }
    }

    /// The left column's width as last dragged; `ShellLayout.columns` draws it narrower where there is less room.
    public var leftWidth: CGFloat {
        didSet { defaults.set(Double(leftWidth), forKey: Keys.leftWidth) }
    }

    /// The left column's sections as `LeftSection.key`s, in the order the user set; empty is their own order.
    public var leftSectionOrder: [String] {
        didSet { defaults.set(leftSectionOrder, forKey: Keys.leftSectionOrder) }
    }

    /// The `LeftSection.key`s of the left column's hidden sections: `LeftSection.hiddenByDefault` until the
    /// user shows or hides one in Settings > Layout.
    public var hiddenLeftSections: [String] {
        didSet { defaults.set(hiddenLeftSections, forKey: Keys.hiddenLeftSections) }
    }

    /// Canonical project folders whose Board tab was added from the strip's + menu.
    private var boardProjects: [String] {
        didSet { defaults.set(boardProjects, forKey: Keys.boardProjects) }
    }

    public func isBoardAdded(to project: String) -> Bool {
        boardProjects.contains(ProjectPath.canonical(project))
    }

    public func setBoardAdded(_ added: Bool, to project: String) {
        let canonical = ProjectPath.canonical(project)
        if added {
            if !boardProjects.contains(canonical) { boardProjects.append(canonical) }
        } else {
            boardProjects.removeAll { $0 == canonical }
        }
    }

    /// Hides or shows `section` in the left column. The tree can't be hidden: asking is a bug.
    public func setLeftSection(_ section: LeftSection, hidden: Bool) {
        precondition(section.isHidable, "the \(section.key) section can't be hidden")
        if hidden {
            if !hiddenLeftSections.contains(section.key) { hiddenLeftSections.append(section.key) }
        } else {
            hiddenLeftSections.removeAll { $0 == section.key }
        }
    }

    /// Moves `section` one place up (-1) or down (+1) among the sections Settings lists now.
    public func moveLeftSection(_ section: LeftSection, by offset: Int, among available: [LeftSection]) {
        leftSectionOrder = LeftColumnLayout.moving(section, by: offset, in: available, order: leftSectionOrder)
    }

    private let defaults: UserDefaults
    private let modelStore: AgentModelStore

    public init(defaults: UserDefaults = .standard, modelStore: AgentModelStore = .applicationSupport) {
        self.defaults = defaults
        self.modelStore = modelStore
        self.hotKeyPreset = defaults.string(forKey: Keys.hotKey)
            .flatMap(HotKeyPreset.init(rawValue:)) ?? .none
        self.leftColumnCollapsed = defaults.bool(forKey: Keys.leftColumnCollapsed)
        self.browserRepositories = Set(defaults.stringArray(forKey: Keys.browserRepositories) ?? [])
        let loaded = modelStore.loaded()
        self.agentModels = loaded.settings
        self.codeGraphProblem = loaded.codeGraphProblem
        var apps: [LinkCAppSetting] = []
        if let data = defaults.data(forKey: Keys.linkCApps) {
            do {
                apps = try JSONDecoder().decode([LinkCAppSetting].self, from: data)
            } catch {
                // The user's list is never silently destroyed: keep the raw bytes under a
                // separate key before starting empty, so a future fix (or the user) can recover
                // it — only the log line was here before, and a log line is not a backup.
                defaults.set(data, forKey: Keys.linkCAppsUnreadable)
                NSLog("[linkC] the Settings apps are unreadable, starting with none — %@", String(describing: error))
            }
        }
        let storedProjects = defaults.object(forKey: Keys.discordProjects)
        if let storedProjects, !(storedProjects is [String]) {
            // The list is kept aside under its own key so it can be recovered, and until the projects are set
            // again in Settings their events go to the default webhook.
            defaults.set(storedProjects, forKey: Keys.discordProjectsUnreadable)
            NSLog("[linkC] the Discord project list is unreadable, starting with none")
        }
        self.discordProjects = storedProjects as? [String] ?? []
        self.showsInspector = defaults.object(forKey: Keys.showsInspector) as? Bool ?? true
        self.selectedTheme = defaults.string(forKey: Keys.selectedTheme)
        self.settingsCategory = defaults.string(forKey: Keys.settingsCategory)
            .flatMap(SettingsCategory.init(rawValue:)) ?? .general
        let storedSide = defaults.string(forKey: Keys.inspectorSide)
        let side = storedSide.flatMap(InspectorSide.init(rawValue:))
        if let storedSide, side == nil {
            NSLog("[linkC] unknown inspector side %@ in the preferences, using the left", storedSide)
        }
        self.inspectorSide = side ?? .left
        self.showsCanvas = defaults.object(forKey: Keys.showsCanvas) as? Bool ?? true
        self.canvasWidth = (defaults.object(forKey: Keys.canvasWidth) as? Double).map { CGFloat($0) }
            ?? ShellLayout.defaultCanvasWidth
        self.leftWidth = (defaults.object(forKey: Keys.leftWidth) as? Double).map { CGFloat($0) }
            ?? ShellLayout.defaultLeftWidth
        self.showsSystemBar = defaults.object(forKey: Keys.showsSystemBar) as? Bool ?? true
        self.startsToolServersOnFirstUse = defaults.object(forKey: Keys.startsToolServersOnFirstUse) as? Bool ?? true
        self.switchedOffToolServers = Set(defaults.stringArray(forKey: Keys.switchedOffToolServers) ?? [])
        self.leftSectionOrder = defaults.stringArray(forKey: Keys.leftSectionOrder) ?? []
        self.hiddenLeftSections = defaults.stringArray(forKey: Keys.hiddenLeftSections)
            ?? LeftSection.hiddenByDefault.map(\.key)
        self.linkCApps = apps
        let storedBoardProjects = defaults.object(forKey: Keys.boardProjects)
        if let storedBoardProjects, !(storedBoardProjects is [String]) {
            defaults.set(storedBoardProjects, forKey: Keys.boardProjectsUnreadable)
            NSLog("[linkC] the projects with an added Board are unreadable, starting with none")
        }
        self.boardProjects = (storedBoardProjects as? [String] ?? []).reduce(into: []) { canonical, project in
            let project = ProjectPath.canonical(project)
            if !canonical.contains(project) { canonical.append(project) }
        }
    }
}
