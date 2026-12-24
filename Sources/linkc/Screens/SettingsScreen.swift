import SwiftUI
import LinkCKit

/// linkC's own settings, one page at a time: the switcher at the top picks the page, and Settings opens on the
/// page chosen last (`AppPreferences.settingsCategory`). Launch at login is the system's (SMAppService), read
/// fresh each time the screen appears. Claude's config is deliberately not here; the other screens cover it.
struct SettingsScreen: View {
    let model: AppModel

    @State private var launchAtLogin = false
    @State private var loginItemBusy = false
    @State private var errorText: String?
    /// Where Graphify is, or nil when it is not installed. Read when the screen appears, like the
    /// login item, not while drawing; `graphifyChecked` keeps "not found" off the first frame.
    @State private var graphifyPath: String?
    @State private var graphifyChecked = false
    @State private var addingDiscordProject: String?
    /// A decode error from a folder's own `.linkc/app.json`, surfaced once under the row
    /// `addApp()` just appended — keyed by folder so the right row seeds its error text from it
    /// the moment it's created.
    @State private var addedWithDecodeError: [String: String] = [:]

    private var category: SettingsCategory { model.preferences.settingsCategory }

    var body: some View {
        VStack(spacing: 0) {
            SettingsTabs(selection: Binding(
                get: { model.preferences.settingsCategory },
                set: { model.preferences.settingsCategory = $0 }
            ), trailing: "linkC \(Self.versionLabel)")

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 2) {
                    page
                }
                .frame(maxWidth: category == .models ? SettingsLayout.wideColumn : Theme.contentMaxWidth,
                       alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }

            if let errorText {
                ErrorBar(message: errorText)
            }
        }
        .onAppear {
            launchAtLogin = LoginItem.isEnabled
            graphifyPath = Graphify.resolve()
            graphifyChecked = true
            if let refresher = model.coordinator?.modelListRefresher {
                Task { await refresher.refreshNow() }
            }
        }
    }

    @ViewBuilder private var page: some View {
        switch category {
        case .general: generalPage
        case .layout: LayoutPage(preferences: model.preferences,
                                 modSections: (model.modHost?.surfaces ?? []).filter { $0.kind == .inspector })
        case .providers: providersPage
        case .models: modelsPage
        case .mods: ModsPage(model: model)
        case .apps: appsPage
        case .discord: discordPage
        }
    }

    // MARK: - General

    @ViewBuilder private var generalPage: some View {
        SettingRow(title: "launch at login") {
            Toggle("", isOn: Binding(
                get: { launchAtLogin },
                set: { setLaunchAtLogin($0) }
            ))
            .settingsSwitch()
            .disabled(loginItemBusy)
        }
        SettingRow(title: "toggle panel shortcut") {
            Picker("", selection: Binding(
                get: { model.preferences.hotKeyPreset },
                set: { model.preferences.hotKeyPreset = $0 }
            )) {
                ForEach(AppPreferences.HotKeyPreset.allCases) { preset in
                    Text(preset.label).tag(preset)
                }
            }
            .settingsMenu()
        }
        .help("A global shortcut that opens and closes the panel from anywhere.")
        themeRow
        SettingRow(title: "code graph (Graphify)",
                   detail: graphifyChecked ? Graphify.settingsDetail(foundAt: graphifyPath) : "") {
            Toggle("", isOn: Binding(
                get: { model.preferences.agentModels.codeGraphEnabled },
                set: { model.preferences.agentModels.setCodeGraphEnabled($0) }
            ))
            .settingsSwitch()
        }
        if let problem = model.preferences.codeGraphProblem {
            SettingsNote(problem, tone: Theme.contextWarn)
        }
        SettingRow(title: "tool servers on first use",
                   detail: "A Claude session starts each of your MCP servers when it first calls it, not when it "
                       + "opens. Saves memory. Applies to sessions opened or restarted from now on.") {
            Toggle("", isOn: Binding(
                get: { model.preferences.startsToolServersOnFirstUse },
                set: { model.preferences.startsToolServersOnFirstUse = $0 }
            ))
            .settingsSwitch()
        }
        modelsSaveRefusalNote
    }

    /// The theme in use, against what the mods define now.
    private var themeChoice: ThemeChoice {
        ThemeChoice.resolve(selected: model.preferences.selectedTheme, themes: model.modHost?.themes ?? [])
    }

    /// linkC's own theme, and each theme a mod defines. A saved theme that no mod defines now stays in the menu,
    /// so choosing linkC again is a change the menu can make.
    @ViewBuilder private var themeRow: some View {
        let themes = model.modHost?.themes ?? []
        let choice = themeChoice
        SettingRow(title: "theme",
                   detail: themes.isEmpty ? "Mods with the \"theme\" permission can add themes." : "") {
            Picker("", selection: Binding(
                get: { model.preferences.selectedTheme },
                set: { model.preferences.selectedTheme = $0 }
            )) {
                Text("linkC").tag(String?.none)
                ForEach(themes) { theme in
                    Text("\(theme.name) · \(theme.mod.name)").tag(String?.some(theme.id))
                }
                if case .unavailable(let id) = choice {
                    Text("\(id) (not loaded)").tag(String?.some(id))
                }
            }
            .settingsMenu()
        }
        if case .unavailable(let id) = choice {
            SettingsNote("Theme \"\(id)\" is not loaded (its mod is off or failed); showing linkC.",
                         tone: Theme.contextWarn)
        }
    }

    /// Why `models.json` refused the last change to the model tiers or the Code graph setting; nothing when it took it.
    @ViewBuilder private var modelsSaveRefusalNote: some View {
        if let modelsSaveRefusal = model.preferences.modelsSaveRefusal {
            SettingsNote(modelsSaveRefusal, tone: Theme.contextWarn)
        }
    }

    // MARK: - Providers

    @ViewBuilder private var providersPage: some View {
        let refresher = model.coordinator?.modelListRefresher
        SettingsNote("Off: never routed, delegated or handed work, and left out of every menu. "
                     + "Open sessions keep running.")
        ForEach(AgentKind.peers, id: \.self) { agent in
            SettingRow(title: agent.displayName) {
                Toggle(agent.displayName, isOn: Binding(
                    get: { model.preferences.agentModels.isEnabled(agent) },
                    set: { isOn in
                        model.preferences.agentModels.setEnabled(isOn, for: agent)
                        model.agentSwitched(agent)
                        // Its CLI was not listed while it was off.
                        if isOn { Task { await refresher?.refreshNow() } }
                    }
                ))
                .settingsSwitch()
            }
        }
    }

    // MARK: - Models

    @ViewBuilder private var modelsPage: some View {
        let refresher = model.coordinator?.modelListRefresher
        let lists = refresher?.lists ?? [:]
        let tiered: [AgentKind] = [.claude, .codex, .agy, .grok, .opencode, .kilo, .crush, .dsh]
        let agents = tiered.filter(model.preferences.agentModels.isEnabled)
        HStack(spacing: 8) {
            Text("Each tier's model and effort. Pick Other… to type an id.")
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.textTertiary)
            Spacer(minLength: 8)
            // The refresher is observable: this view redraws when a refresh ends, and never reads the cache file itself.
            if refresher?.isRefreshing == true {
                Text("refreshing the model lists…")
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.textTertiary)
            } else {
                TUITextButton(label: "refresh", tone: Theme.accent, help: "List each agent's models again") {
                    Task { await refresher?.refreshNow() }
                }
            }
        }
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.bottom, 4)
        if let cacheProblem = refresher?.cacheProblem {
            SettingsNote(cacheProblem, tone: Theme.statusError)
        }
        // The column titles only over the one-line rows. (EmptyView would be no candidate at all.)
        ViewThatFits(in: .horizontal) {
            ModelTableHeader()
            Color.clear.frame(width: 0, height: 0)
        }
        ForEach(agents, id: \.self) { agent in
            AgentModelRow(preferences: model.preferences, agent: agent, lists: lists)
        }
        modelsSaveRefusalNote
    }

    // MARK: - Apps

    @ViewBuilder private var appsPage: some View {
        SettingsNote("These open in every project, from the + menu. A project can also ship its own `.linkc/app.json`.")
        ForEach(model.preferences.linkCApps) { setting in
            AppSettingRow(
                preferences: model.preferences,
                folder: setting.folder,
                manifest: setting.manifest,
                initialError: addedWithDecodeError[setting.folder],
                onCommitted: { addedWithDecodeError[setting.folder] = nil },
                onRemove: {
                    model.preferences.linkCApps.removeAll { $0.folder == setting.folder }
                    addedWithDecodeError[setting.folder] = nil
                }
            )
        }
        SettingsActions {
            TUITextButton(label: "+ add app…", help: "Choose an app's folder") { addApp() }
        }
    }

    // MARK: - Discord

    @ViewBuilder private var discordPage: some View {
        SettingsNote(
            "Posts agents finishing or needing you, tasks, closed workers and rate limits. A project's own webhook "
                + "also takes its subfolders and worktrees; the rest go to the default. URLs stay in your Keychain. "
                + "Name each webhook \u{201C}linkC\u{201D} in Discord: posts show that name.")
        if let discord = model.discord {
            DiscordWebhookRow(discord: discord, account: DiscordWebhooks.defaultAccount, title: "default")
            ForEach(discord.webhooks.projects, id: \.self) { folder in
                DiscordWebhookRow(discord: discord, account: folder,
                                  title: (folder as NSString).lastPathComponent)
            }
            if let folder = addingDiscordProject, !discord.webhooks.projects.contains(folder) {
                DiscordWebhookRow(discord: discord, account: folder,
                                  title: (folder as NSString).lastPathComponent,
                                  opensEditing: true, onDone: { addingDiscordProject = nil })
                    .id(folder)
            }
            SettingsActions {
                TUITextButton(label: "+ add project…", help: "Give a project a webhook of its own") {
                    addDiscordProject()
                }
            }
        }
    }

    // MARK: - Actions

    private static var versionLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        loginItemBusy = true
        launchAtLogin = enabled  // reflect intent immediately; reverted below on failure
        Task {
            defer { loginItemBusy = false }
            do {
                try await LoginItem.setEnabled(enabled)
                errorText = nil
            } catch {
                errorText = "Couldn't update Login Items: \(error.localizedDescription)"
            }
            launchAtLogin = LoginItem.isEnabled  // system truth, whatever happened
        }
    }

    private func addDiscordProject() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the project folder whose events go to a webhook of their own"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let folder = ProjectPath.canonical(url.path)
        if model.discord?.webhooks.projects.contains(folder) == true {
            errorText = "This project already has a webhook."
        } else {
            errorText = nil
            addingDiscordProject = folder
        }
    }

    /// Add app…: pick a folder, prefill from its own `.linkc/app.json` when it has one and it
    /// decodes, prefill with defaults otherwise (showing the decode error under the new row when
    /// the file exists but is broken), then register the app for every project.
    private func addApp() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Add"
        panel.message = "Choose an app's folder"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let folder = (url.path as NSString).standardizingPath
        guard !model.preferences.linkCApps.contains(where: { ($0.folder as NSString).standardizingPath == folder }) else {
            errorText = "Already registered."
            return
        }
        let manifestURL = url.appendingPathComponent(LinkCAppManifest.relativePath)
        let defaultManifest = LinkCAppManifest(name: url.lastPathComponent, start: [], health: "/", path: "/")
        var manifest = defaultManifest
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            do {
                manifest = try LinkCAppManifest.decode(Data(contentsOf: manifestURL))
            } catch {
                addedWithDecodeError[folder] = error.localizedDescription
            }
        }
        model.preferences.linkCApps.append(LinkCAppSetting(folder: folder, manifest: manifest))
    }
}

// MARK: - Layout pieces

enum SettingsLayout {
    /// Every row's text starts this far in from the page's edge.
    static let inset: CGFloat = 6
    /// The Models page is a table, wider than the reading column.
    static let wideColumn: CGFloat = 900
    static let agentColumn: CGFloat = 136
    static let tierColumn: CGFloat = 200
}

/// The page switcher: one word per page, the chosen one raised with the UI accent under it, as the tab
/// row draws its tabs. `trailing` sits dim at the right end.
struct SettingsTabs: View {
    @Binding var selection: SettingsCategory
    let trailing: String

    var body: some View {
        HStack(spacing: 0) {
            ForEach(SettingsCategory.allCases) { category in
                SettingsTab(label: category.label, isSelected: category == selection) { selection = category }
            }
            Spacer(minLength: 12)
            Text(trailing)
                .font(Theme.mono(Theme.smallSize))
                .monospacedDigit()
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
                .padding(.trailing, 12)
        }
        .padding(.leading, 6)
        .frame(height: 30)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }
}

private struct SettingsTab: View {
    let label: String
    let isSelected: Bool
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Text(label)
                .font(Theme.mono())
                .foregroundStyle(isSelected ? Theme.textPrimary : (hovering ? Theme.textPrimary : Theme.textSecondary))
                .padding(.horizontal, 10)
                .frame(height: 29)
                .background(isSelected ? Theme.raised : (hovering ? Theme.raisedHover : Color.clear))
                .overlay(alignment: .bottom) {
                    if isSelected { Rectangle().fill(Theme.ui).frame(height: 2) }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

/// A dim line of explanation, or in `tone` a warning or error that belongs to the page.
struct SettingsNote: View {
    let text: String
    let tone: Color

    init(_ text: String, tone: Color = Theme.textTertiary) {
        self.text = text
        self.tone = tone
    }

    var body: some View {
        Text(text)
            .font(Theme.mono(Theme.smallSize))
            .foregroundStyle(tone)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, SettingsLayout.inset)
            .padding(.vertical, 4)
    }
}

/// A page's own actions, in a row under its list.
struct SettingsActions<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            content()
            Spacer()
        }
        .padding(.horizontal, SettingsLayout.inset - 3)
        .padding(.top, 4)
    }
}

extension View {
    /// A Settings on/off switch.
    func settingsSwitch() -> some View {
        toggleStyle(.switch).controlSize(.mini).labelsHidden()
    }

    /// A Settings pop-up menu, as wide as its choice.
    func settingsMenu() -> some View {
        pickerStyle(.menu).labelsHidden().controlSize(.small).fixedSize()
    }
}

/// The Models table's column titles, over `AgentModelRow`'s wide layout.
private struct ModelTableHeader: View {
    var body: some View {
        HStack(spacing: 8) {
            Text("").frame(width: SettingsLayout.agentColumn, alignment: .leading)
            ForEach(ModelTier.resolutionOrder, id: \.self) { tier in
                Text(tier.label.lowercased()).frame(width: SettingsLayout.tierColumn, alignment: .leading)
            }
            Text("default")
            Spacer(minLength: 0)
        }
        .font(Theme.mono(Theme.smallSize))
        .foregroundStyle(Theme.textTertiary)
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.bottom, 2)
    }
}

/// One agent on the Models page: its model and effort for each tier, and the tier a session opened without one
/// gets. One line when the page is wide enough, else the agent over one line per tier. When its list was
/// fetched is in the name's tooltip; a failed listing shows under the row.
private struct AgentModelRow: View {
    let preferences: AppPreferences
    let agent: AgentKind
    let lists: [AgentKind: AgentModelList]

    var body: some View {
        let choices = TierModelChoices.make(
            agent: agent, lists: lists, settings: preferences.agentModels,
            current: preferences.agentModels.model(for: agent, tier: .standard) ?? "")
        VStack(alignment: .leading, spacing: 2) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 8) {
                    name(choices).frame(width: SettingsLayout.agentColumn, alignment: .leading)
                    ForEach(ModelTier.resolutionOrder, id: \.self) { tier in
                        tierFields(tier).frame(width: SettingsLayout.tierColumn, alignment: .leading)
                    }
                    defaultTierPicker
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        name(choices)
                        Spacer(minLength: 8)
                        Text("default").font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textTertiary)
                        defaultTierPicker
                    }
                    ForEach(ModelTier.resolutionOrder, id: \.self) { tier in
                        HStack(alignment: .top, spacing: 8) {
                            Text(tier.label.lowercased())
                                .font(Theme.mono(Theme.smallSize))
                                .foregroundStyle(Theme.textTertiary)
                                .frame(width: 64, alignment: .leading)
                            tierFields(tier)
                        }
                        .padding(.leading, 12)
                    }
                }
            }
            if let error = choices.listError {
                Text(error)
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.statusError)
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.vertical, 3)
    }

    private func name(_ choices: TierModelChoices) -> some View {
        Text(agent.displayName)
            .font(Theme.mono())
            .foregroundStyle(Theme.textSecondary)
            .lineLimit(1)
            .truncationMode(.tail)
            .padding(.top, 2)
            .help(choices.listAgeText.map { "Listed \($0)" } ?? agent.displayName)
    }

    private func tierFields(_ tier: ModelTier) -> some View {
        HStack(alignment: .top, spacing: 4) {
            TierModelField(preferences: preferences, agent: agent, tier: tier, lists: lists)
            TierEffortField(preferences: preferences, agent: agent, tier: tier, lists: lists)
        }
    }

    private var defaultTierPicker: some View {
        Picker("", selection: Binding(
            get: { preferences.agentModels.defaultTier(for: agent) },
            set: { newValue in
                var edited = preferences.agentModels
                edited.setDefaultTier(newValue, for: agent)
                preferences.agentModels = edited
            }
        )) {
            ForEach(ModelTier.resolutionOrder, id: \.self) { tier in
                Text(tier.label).tag(tier)
            }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .controlSize(.mini)
        .fixedSize()
        .help("The tier a session opened without one gets")
    }
}

/// One Discord webhook in Settings: its name, its webhook's id (never the URL) and status, and
/// set / test / remove. The URL is typed into a secure field and cleared once stored.
private struct DiscordWebhookRow: View {
    let discord: DiscordNotifier<ContinuousClock>
    let account: String
    let title: String
    /// Opens with the field showing: a project just added has no webhook yet.
    var opensEditing = false
    var onDone: () -> Void = {}

    @State private var editing = false
    @State private var text = ""
    @State private var error: String?

    private var state: DiscordWebhookState { discord.webhooks.state(for: account) }

    private var isSet: Bool {
        if case .set = state { return true }
        return false
    }

    private var detail: String {
        switch state {
        case .notSet: "Not set"
        case .set(let webhook): "Webhook \(webhook.id) · \(discord.status(for: account).label(now: Date()))"
        case .missing: WebhookStatus.missing.label(now: Date())
        case .unreadable(let reason): reason
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title)
                    .font(Theme.mono())
                    .foregroundStyle(Theme.textSecondary)
                    .lineLimit(1)
                Text(detail)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(detail)
                Spacer(minLength: 8)
                if isSet { TUITextButton(label: "test", help: "Post a test message") { run { try discord.sendTest(to: account) } } }
                TUITextButton(label: isSet ? "change" : "set", help: "Paste a webhook URL") { editing.toggle() }
                if state != .notSet || account != DiscordWebhooks.defaultAccount {
                    TUITextButton(label: "remove", help: "Forget this webhook") {
                        run {
                            try discord.remove(account)
                            onDone()
                        }
                    }
                }
            }
            if editing {
                HStack(spacing: 6) {
                    SecureField("https://discord.com/api/webhooks/…", text: $text)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.mini)
                        .onSubmit { save() }
                    TUITextButton(label: "save", help: "Store the webhook in the Keychain") { save() }
                }
            }
            if let error {
                Text(error)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.contextWarn)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.vertical, 3)
        .onAppear { if opensEditing { editing = true } }
    }

    private func save() {
        run {
            try discord.set(text, for: account)
            text = ""
            editing = false
            onDone()
        }
    }

    private func run(_ action: () throws -> Void) {
        do {
            try action()
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Settings > Layout: the system bar, where the inspector goes, the left column's sections (their order, and
/// which show), and the mod canvas. Each change takes effect at once.
private struct LayoutPage: View {
    let preferences: AppPreferences
    /// Every mod's inspector section, whichever project it shows for.
    let modSections: [ModSurface]

    private var sections: [LeftSection] {
        LeftColumnLayout.ordered(LeftSection.builtIns + modSections.map { .mod($0.id) },
                                 order: preferences.leftSectionOrder)
    }

    var body: some View {
        SettingRow(title: "system bar",
                   detail: "A line across the top: this Mac's processor, memory and network, and linkC's share.") {
            Toggle("", isOn: Binding(
                get: { preferences.showsSystemBar },
                set: { preferences.showsSystemBar = $0 }
            ))
            .settingsSwitch()
        }
        SettingRow(title: "inspector side",
                   detail: "Left: the inspector's sections stack under the project tree, and the mod canvas is "
                       + "on the right. Right: the inspector is the right column, and the canvas is off.") {
            Picker("", selection: Binding(
                get: { preferences.inspectorSide },
                set: { preferences.inspectorSide = $0 }
            )) {
                ForEach(InspectorSide.allCases) { side in
                    Text(side.rawValue).tag(side)
                }
            }
            .settingsMenu()
        }
        SettingRow(title: "mod canvas",
                   detail: "Mods draw here with $.canvas.section. Drag its left edge to resize it.") {
            Toggle("", isOn: Binding(
                get: { preferences.showsCanvas },
                set: { preferences.showsCanvas = $0 }
            ))
            .settingsSwitch()
        }
        .disabled(preferences.inspectorSide == .right)
        SectionHeader(title: "LEFT COLUMN")
            .padding(.top, 10)
        if preferences.inspectorSide == .right {
            SettingsNote("With the inspector on the right, the left column holds the project tree alone.")
        }
        let all = sections
        ForEach(Array(all.enumerated()), id: \.element) { index, section in
            SettingRow(title: name(of: section)) {
                HStack(spacing: 2) {
                    TUITextButton(label: "↑", help: "Move up") {
                        preferences.moveLeftSection(section, by: -1, among: all)
                    }
                    .disabled(index == 0)
                    TUITextButton(label: "↓", help: "Move down") {
                        preferences.moveLeftSection(section, by: 1, among: all)
                    }
                    .disabled(index == all.count - 1)
                    if section.isHidable {
                        Toggle("", isOn: Binding(
                            get: { !preferences.hiddenLeftSections.contains(section.key) },
                            set: { preferences.setLeftSection(section, hidden: !$0) }
                        ))
                        .settingsSwitch()
                        .help("Show this section")
                    } else {
                        Text("always").font(Theme.mono(Theme.smallSize)).foregroundStyle(Theme.textTertiary)
                            .help("The project tree always shows")
                    }
                }
            }
            .disabled(preferences.inspectorSide == .right && section != .tree)
        }
    }

    private func name(of section: LeftSection) -> String {
        switch section {
        case .tree: return "projects"
        case .session: return "session"
        case .usage: return "usage"
        case .tasks: return "tasks"
        case .repo: return "in this repo"
        case .mod(let id):
            guard let surface = modSections.first(where: { $0.id == id }) else { return id }
            return "\(surface.title) · \(surface.mod.name)"
        }
    }
}

/// One settings row: the title, a dim detail under it when there is one, and the control on the right.
private struct SettingRow<Control: View>: View {
    let title: String
    var detail = ""
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(Theme.mono())
                    .foregroundStyle(Theme.textSecondary)
                if !detail.isEmpty {
                    Text(detail)
                        .font(Theme.mono(Theme.smallSize))
                        .foregroundStyle(Theme.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control()
        }
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.vertical, 4)
    }
}

/// Effort picker beside a tier's model, offering only the levels that model takes, or a dash
/// when there are none: the agent's CLI has no effort knob linkC can set (Cursor/Grok bake it into
/// model ids; OpenCode/Kilo's TUI has no flag), or, for agy, the model lists no level.
private struct TierEffortField: View {
    let preferences: AppPreferences
    let agent: AgentKind
    let tier: ModelTier
    let lists: [AgentKind: AgentModelList]

    private var tierModel: String? { preferences.agentModels.model(for: agent, tier: tier) }
    private var listed: [ListedModel]? { ModelListCache.liveModels(for: agent, lists: lists) }

    /// The level the tier runs at: its effort, or for agy the level its model id names when agy does
    /// not list that effort for it.
    private var shownLevel: ReasoningEffort {
        let effort = preferences.agentModels.effort(for: agent, tier: tier) ?? ReasoningEffort.default(for: tier)
        guard agent == .agy, let tierModel else { return effort }
        return AgyEffort.runningLevel(id: tierModel, effort: effort, listed: listed) ?? effort
    }

    var body: some View {
        switch AgentEffortSupport.forModel(tierModel, agent: agent, listed: listed) {
        case .unsupported(let reason):
            // A dash, not the same words in every tier's cell: why is in its tooltip.
            let summary = AgentEffortSupport.forAgent(agent).isSupported
                ? "No effort for this model" : "No effort setting in \(agent.displayName)"
            Text("—")
                .font(Theme.mono(Theme.smallSize))
                .foregroundStyle(Theme.textTertiary)
                .frame(width: 72, alignment: .leading)
                .padding(.top, 3)
                .help("\(summary). \(reason)")
        case .levels(let levels):
            Picker(tier.label + " effort", selection: Binding(
                get: { shownLevel },
                set: { newValue in
                    var edited = preferences.agentModels
                    edited.setEffort(newValue, for: agent, tier: tier)
                    preferences.agentModels = edited
                }
            )) {
                ForEach(levels, id: \.self) { level in
                    Text(level.label).tag(level)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 72, alignment: .leading)
        }
    }
}

/// One tier's model picker: listed ids, plus "Other…" which reveals a text field for a typed id.
/// Typed text commits on submit or blur — never per keystroke — so a half-typed id is never the
/// live mapping a relay tick could launch with. OpenCode, Crush and DeepSeek refuse a non-free typed id.
private struct TierModelField: View {
    let preferences: AppPreferences
    let agent: AgentKind
    let tier: ModelTier
    let lists: [AgentKind: AgentModelList]

    @State private var text: String = ""
    @State private var pickingOther = false
    @FocusState private var isFocused: Bool

    private var choices: TierModelChoices {
        TierModelChoices.make(
            agent: agent, lists: lists, settings: preferences.agentModels, current: currentValue)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Picker(tier.label, selection: Binding(
                get: { pickingOther ? TierModelChoices.otherLabel : choices.selectedOption },
                set: { select($0) }
            )) {
                ForEach(choices.optionLabels, id: \.self) { label in
                    Text(label).tag(label)
                }
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .controlSize(.mini)
            .frame(width: 120, alignment: .leading)

            if pickingOther || choices.showsOtherField {
                TextField(tier.label, text: $text)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.mini)
                    .frame(width: 120)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onChange(of: isFocused) { wasFocused, nowFocused in
                        if wasFocused && !nowFocused { commit() }
                    }
                if let error = TierModelChoices.validationError(
                    forTypedId: text, agent: agent, goConnected: goConnected) {
                    Text(error)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.statusError)
                        .frame(width: 120, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                } else if let warning = TierModelChoices.warning(forTypedId: text, agent: agent, lists: lists) {
                    Text(warning)
                        .font(.system(size: 9))
                        .foregroundStyle(Theme.contextWarn)
                        .frame(width: 120, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .onAppear {
            text = currentValue
            pickingOther = choices.showsOtherField
        }
    }

    private var currentValue: String {
        preferences.agentModels.model(for: agent, tier: tier) ?? ""
    }

    /// Whether OpenCode Go is connected, read from the same lists the picker shows.
    private var goConnected: Bool {
        OpenCodeGo.isConnected(in: lists[.opencode]?.models ?? [])
    }

    private func select(_ label: String) {
        if label == TierModelChoices.otherLabel {
            pickingOther = true
            return
        }
        pickingOther = false
        text = label
        commit(force: label)
    }

    private func commit(force value: String? = nil) {
        let next = (value ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        // A model linkC cannot run is not written: a non-free OpenCode (unless it is Go's while Go is
        // connected), Crush or DeepSeek id. The refusal stays under the field, with the typed text.
        guard TierModelChoices.validationError(forTypedId: next, agent: agent, goConnected: goConnected) == nil
        else { return }
        guard next != currentValue else { return }
        var edited = preferences.agentModels
        edited.setModel(next, for: agent, tier: tier)
        preferences.agentModels = edited
    }
}

/// One Settings app editor: the folder (read-only, middle-truncated), its four manifest fields,
/// a Remove button, and a red error line when the last commit was rejected. `folder` is the
/// setting's stable identity — `manifest` and `initialError` only seed the row's local state the
/// first time it appears; after that, every edit reads and writes `preferences.linkCApps` fresh,
/// by folder, so a sibling row's commit never clobbers this one.
private struct AppSettingRow: View {
    let preferences: AppPreferences
    let folder: String
    let onCommitted: () -> Void
    let onRemove: () -> Void

    @State private var nameText: String
    @State private var startText: String
    @State private var healthText: String
    @State private var pathText: String
    @State private var errorText: String?

    init(
        preferences: AppPreferences,
        folder: String,
        manifest: LinkCAppManifest,
        initialError: String?,
        onCommitted: @escaping () -> Void,
        onRemove: @escaping () -> Void
    ) {
        self.preferences = preferences
        self.folder = folder
        self.onCommitted = onCommitted
        self.onRemove = onRemove
        _nameText = State(initialValue: manifest.name)
        _startText = State(initialValue: CommandLineSplit.join(manifest.start))
        _healthText = State(initialValue: manifest.health)
        _pathText = State(initialValue: manifest.path)
        _errorText = State(initialValue: initialError)
    }

    /// The manifest as currently stored — read fresh, never the value captured at `init`, so a
    /// commit always builds on top of whatever the store actually holds.
    private var storedManifest: LinkCAppManifest? {
        preferences.linkCApps.first { $0.folder == folder }?.manifest
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text((folder as NSString).abbreviatingWithTildeInPath)
                    .font(Theme.mono(Theme.smallSize))
                    .foregroundStyle(Theme.textTertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                TUITextButton(label: "remove", help: "Stop offering this app", action: onRemove)
            }
            HStack(spacing: 6) {
                CommitField(placeholder: "Name", text: $nameText, width: 90, onCommit: commit)
                CommitField(placeholder: "Start command", text: $startText, width: 170, onCommit: commit)
                CommitField(placeholder: "Health path", text: $healthText, width: 80, onCommit: commit)
                CommitField(placeholder: "Page path", text: $pathText, width: 80, onCommit: commit)
            }
            if let errorText {
                Text(errorText)
                    .font(Theme.mono(10))
                    .foregroundStyle(Theme.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, SettingsLayout.inset)
        .padding(.vertical, 4)
    }

    private func commit() {
        do {
            let start = try CommandLineSplit.split(startText)
            let candidate = try LinkCAppManifest(
                name: nameText,
                start: start,
                health: healthText,
                path: pathText,
                env: storedManifest?.env ?? [:],
                port: storedManifest?.port
            ).validated()
            var apps = preferences.linkCApps
            guard let index = apps.firstIndex(where: { $0.folder == folder }) else { return }
            apps[index] = LinkCAppSetting(folder: folder, manifest: candidate)
            preferences.linkCApps = apps
            errorText = nil
            onCommitted()
        } catch let error as LinkCError {
            errorText = error.localizedDescription
        } catch {
            errorText = error.localizedDescription
        }
    }
}

/// One editable field inside an `AppSettingRow`. Commits on submit and on losing focus — never
/// per keystroke — the same pattern as `TierModelField`, generalized to an external binding so
/// several fields can share one row's commit.
private struct CommitField: View {
    let placeholder: String
    @Binding var text: String
    let width: CGFloat
    let onCommit: () -> Void

    @FocusState private var isFocused: Bool

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .controlSize(.mini)
            .frame(width: width)
            .focused($isFocused)
            .onSubmit(onCommit)
            .onChange(of: isFocused) { wasFocused, nowFocused in
                if wasFocused && !nowFocused { onCommit() }
            }
    }
}
