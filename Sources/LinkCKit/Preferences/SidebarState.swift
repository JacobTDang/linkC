import Foundation
import Observation

/// The sidebar's remembered layout: the order projects were first opened in, per-folder
/// expand/collapse choices, and which collapsible sections are open. Persisted as one JSON value
/// in an injectable UserDefaults suite (as `AppPreferences` is), so tests never touch the real domain.
@MainActor
@Observable
public final class SidebarState {
    public enum Section: String, Codable, CaseIterable, Sendable {
        // `servers`, `cloud`, `usage` and `earlier` no longer have a section, but saved state may still
        // name them: removing a case would fail the whole decode and reset every open section.
        case more, servers, cloud, usage, earlier
    }

    private struct Stored: Codable {
        var projectOrder: [String] = []
        var expandOverrides: [String: Bool] = [:]
        var openSections: Set<Section> = []
        var boardViewports: [String: BoardViewport]?
        var terminalProjects: [String: String]?
        var openApps: [String: [OpenApp]]?
        var splits: StoredSplits?
        var windows: StoredWindows?
        /// The orchestrator labels as an older linkC kept them, read once and written as `labels`.
        var orchestrators: [String]?
        var labels: [String: SessionRole]?
        var acceptsPermissions: [String]?
        var worktrees: [String: WorktreePlace]?
    }

    /// One project's stored split. An entry that doesn't decode keeps the error instead of failing the
    /// whole `Stored` decode, so one bad split can't take the rest of the sidebar with it.
    private struct SplitEntry: Codable {
        let split: Result<ProjectSplit, Error>
        init(_ split: ProjectSplit) { self.split = .success(split) }
        init(from decoder: Decoder) throws { split = Result { try ProjectSplit(from: decoder) } }
        func encode(to encoder: Encoder) throws { try split.get().encode(to: encoder) }
    }

    /// The stored `splits` field. A value of the wrong type keeps the error too, for the same reason: it
    /// costs the splits, not the rest of the sidebar.
    private struct StoredSplits: Codable {
        let entries: Result<[String: SplitEntry], Error>
        init(_ splits: [String: ProjectSplit]) { entries = .success(splits.mapValues(SplitEntry.init)) }
        init(from decoder: Decoder) throws { entries = Result { try [String: SplitEntry](from: decoder) } }
        func encode(to encoder: Encoder) throws { try entries.get().encode(to: encoder) }
    }

    /// One stored torn-off window. An entry that doesn't decode keeps the error, like `SplitEntry`, so one
    /// bad window can't take the rest of the list with it.
    private struct WindowEntry: Codable {
        let window: Result<TornOffWindow, Error>
        init(_ window: TornOffWindow) { self.window = .success(window) }
        init(from decoder: Decoder) throws { window = Result { try TornOffWindow(from: decoder) } }
        func encode(to encoder: Encoder) throws { try window.get().encode(to: encoder) }
    }

    /// The stored `windows` field. A value of the wrong type keeps the error too: it costs the windows,
    /// not the rest of the sidebar.
    private struct StoredWindows: Codable {
        let entries: Result<[WindowEntry], Error>
        init(_ windows: [TornOffWindow]) { entries = .success(windows.map(WindowEntry.init)) }
        init(from decoder: Decoder) throws { entries = Result { try [WindowEntry](from: decoder) } }
        func encode(to encoder: Encoder) throws { try entries.get().encode(to: encoder) }
    }

    static let key = "sidebarState"

    public private(set) var projectOrder: [String]
    public private(set) var expandOverrides: [String: Bool]
    private var openSections: Set<Section>
    /// The project holding the open terminal at the last `noteSelectedProject`. In memory: moving
    /// into a project is what opens it, and that only has meaning within a run.
    @ObservationIgnored private var selectedProject: String?
    /// The projects that were coral at the last `noteCoral`. In memory: a project coral at launch
    /// counts as newly coral once.
    @ObservationIgnored private var coralProjects: Set<String> = []
    private var boardViewports: [String: BoardViewport] = [:]
    public private(set) var terminalProjects: [String: String] = [:]
    private var openAppsByProject: [String: [OpenApp]] = [:]
    private var splitsByProject: [String: ProjectSplit] = [:]
    /// The roles the user gave sessions, by session id. Any number may carry the same one.
    public private(set) var labels: [String: SessionRole] = [:]
    /// The sessions labelled orchestrator: the prompt bar sends to one of the project on screen.
    public var orchestrators: Set<String> { Set(labels.filter { $0.value == .orchestrator }.keys) }
    /// The projects whose permission prompts linkC accepts for the user (`PermissionPrompt.keepsForUser` says which
    /// it leaves). Kept while a project has no session, so it stays as the user set it.
    private var acceptingProjects: Set<String> = []
    /// The folders in use that git last named as worktrees, so their rows sit under their repo from launch on, before
    /// git has answered again. For showing only: a permission is never accepted on it.
    public private(set) var worktrees: [String: WorktreePlace] = [:]
    /// The torn-off windows, in the order they opened.
    public private(set) var tornOff = TornOff()
    private let defaults: UserDefaults

    private static func canonicalViewportKey(_ key: String) -> String {
        if let hashIdx = key.firstIndex(of: "#") {
            let p = String(key[..<hashIdx])
            let slug = String(key[key.index(after: hashIdx)...])
            return "\(ProjectPath.canonical(p))#\(slug)"
        }
        return ProjectPath.canonical(key)
    }

    /// Merges entries of `raw` by canonicalizing each key with `canonicalize`. When multiple raw
    /// keys collapse to one canonical key, keeps the value whose raw key already equals the
    /// canonical key; otherwise, the one whose raw key sorts first (plain string order).
    private static func mergeCanonical<T>(
        _ raw: [String: T],
        canonicalize: (String) -> String
    ) -> [String: T] {
        var grouped: [String: [(rawKey: String, value: T)]] = [:]
        for (rawKey, value) in raw {
            let canonical = canonicalize(rawKey)
            grouped[canonical, default: []].append((rawKey, value))
        }
        var result: [String: T] = [:]
        for (canonical, candidates) in grouped {
            if let exact = candidates.first(where: { $0.rawKey == canonical }) {
                result[canonical] = exact.value
            } else if let best = candidates.min(by: { $0.rawKey < $1.rawKey }) {
                result[canonical] = best.value
            }
        }
        return result
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        var stored = Stored()
        if let data = defaults.data(forKey: Self.key) {
            do {
                stored = try JSONDecoder().decode(Stored.self, from: data)
            } catch {
                NSLog("[linkC] sidebar state is unreadable, starting fresh — %@", String(describing: error))
            }
        }

        var canonicalOrder: [String] = []
        var seenOrder: Set<String> = []
        for path in stored.projectOrder {
            let canonical = ProjectPath.canonical(path)
            if seenOrder.insert(canonical).inserted {
                canonicalOrder.append(canonical)
            }
        }
        projectOrder = canonicalOrder

        var canonicalOverrides: [String: Bool] = [:]
        for path in stored.projectOrder {
            let canonical = ProjectPath.canonical(path)
            if canonicalOverrides[canonical] == nil, let val = stored.expandOverrides[path] {
                canonicalOverrides[canonical] = val
            }
        }
        for (path, val) in stored.expandOverrides {
            let canonical = ProjectPath.canonical(path)
            if canonicalOverrides[canonical] == nil {
                canonicalOverrides[canonical] = val
            }
        }
        expandOverrides = canonicalOverrides

        openSections = stored.openSections

        var canonicalViewports: [String: BoardViewport] = [:]
        let rawViewports = stored.boardViewports ?? [:]
        for path in stored.projectOrder {
            let canonical = ProjectPath.canonical(path)
            if canonicalViewports[canonical] == nil, let vp = rawViewports[path] {
                canonicalViewports[canonical] = vp
            }
        }
        let remainingViewports = rawViewports.filter { canonicalViewports[Self.canonicalViewportKey($0.key)] == nil }
        let mergedDetail = Self.mergeCanonical(remainingViewports, canonicalize: Self.canonicalViewportKey)
        for (canonicalKey, vp) in mergedDetail {
            if canonicalViewports[canonicalKey] == nil {
                canonicalViewports[canonicalKey] = vp
            }
        }
        boardViewports = canonicalViewports

        var canonicalTerminals: [String: String] = [:]
        for (termId, proj) in (stored.terminalProjects ?? [:]) {
            canonicalTerminals[termId] = ProjectPath.canonical(proj)
        }
        terminalProjects = canonicalTerminals

        openAppsByProject = Self.mergeCanonical(stored.openApps ?? [:], canonicalize: ProjectPath.canonical)
        labels = stored.labels ?? Dictionary((stored.orchestrators ?? []).map { ($0, .orchestrator) }, uniquingKeysWith: { first, _ in first })
        worktrees = stored.worktrees ?? [:]
        acceptingProjects = Set((stored.acceptsPermissions ?? []).map(ProjectPath.canonical))

        var readableSplits: [String: ProjectSplit] = [:]
        var droppedSplits = false
        switch stored.splits?.entries {
        case .success(let entries)?:
            for (project, entry) in entries {
                switch entry.split {
                case .success(let split):
                    readableSplits[project] = split
                case .failure(let error):
                    NSLog("[linkC] the stored split for %@ is unreadable — dropped: %@", project, String(describing: error))
                    droppedSplits = true
                }
            }
        case .failure(let error)?:
            NSLog("[linkC] the stored splits are unreadable — all dropped: %@", String(describing: error))
            droppedSplits = true
        case nil:
            break
        }
        splitsByProject = Self.mergeCanonical(readableSplits, canonicalize: ProjectPath.canonical)

        var readableWindows: [TornOffWindow] = []
        var droppedWindows = false
        switch stored.windows?.entries {
        case .success(let entries)?:
            for entry in entries {
                switch entry.window {
                case .success(let window):
                    readableWindows.append(window)
                case .failure(let error):
                    NSLog("[linkC] a stored torn-off window is unreadable — dropped: %@", String(describing: error))
                    droppedWindows = true
                }
            }
        case .failure(let error)?:
            NSLog("[linkC] the stored torn-off windows are unreadable — all dropped: %@", String(describing: error))
            droppedWindows = true
        case nil:
            break
        }
        // A split window is keyed by canonical project path, like the splits and the prune that looks it up.
        let canonicalWindows = readableWindows.map { window -> TornOffWindow in
            switch window.item {
            case .terminal: return window
            case .split(let project): return TornOffWindow(item: .split(ProjectPath.canonical(project)), frame: window.frame)
            case .browser(let project): return TornOffWindow(item: .browser(ProjectPath.canonical(project)), frame: window.frame)
            }
        }
        let recanonicalizedWindows = canonicalWindows != readableWindows
        tornOff = canonicalWindows.reduce(TornOff()) { $0.adding($1.item, frame: $1.frame) }
        let duplicateWindows = canonicalWindows.count != tornOff.windows.count
        if duplicateWindows {
            NSLog("[linkC] the stored torn-off windows listed an item twice — kept the first")
        }

        let changed = stored.projectOrder != projectOrder
            || stored.expandOverrides != expandOverrides
            || (stored.boardViewports ?? [:]) != boardViewports
            || (stored.terminalProjects ?? [:]) != terminalProjects
            || (stored.openApps ?? [:]) != openAppsByProject
            || droppedSplits
            || Set(readableSplits.keys) != Set(splitsByProject.keys)
            || droppedWindows
            || recanonicalizedWindows
            || duplicateWindows
        if changed {
            save()
        }
    }

    public func file(terminal id: String, under project: String) {
        let canonical = ProjectPath.canonical(project)
        guard terminalProjects[id] != canonical else { return }
        terminalProjects[id] = canonical
        save()
    }

    public func unfile(terminal id: String) {
        guard terminalProjects[id] != nil else { return }
        terminalProjects.removeValue(forKey: id)
        save()
    }

    public func pruneTerminals(keeping ids: Set<String>) {
        let kept = terminalProjects.filter { ids.contains($0.key) }
        guard kept != terminalProjects else { return }
        terminalProjects = kept
        save()
    }

    public func label(of session: String) -> SessionRole? { labels[session] }

    /// Labels a session, in place of the label it had, or takes its label off with nil.
    public func setLabel(_ role: SessionRole?, of session: String) {
        guard labels[session] != role else { return }
        labels[session] = role
        save()
    }

    /// Drops the label of every session not in `ids`: one that is gone for good.
    public func pruneLabels(keeping ids: Set<String>) {
        let kept = labels.filter { ids.contains($0.key) }
        guard kept != labels else { return }
        labels = kept
        save()
    }

    public func acceptsPermissions(in project: String) -> Bool {
        acceptingProjects.contains(ProjectPath.canonical(project))
    }

    public func setAcceptsPermissions(in project: String, _ accepts: Bool) {
        let canonical = ProjectPath.canonical(project)
        guard acceptingProjects.contains(canonical) != accepts else { return }
        if accepts { acceptingProjects.insert(canonical) } else { acceptingProjects.remove(canonical) }
        save()
    }

    /// Remembers which folders git named as worktrees, and forgets those it says are none. A failure changes nothing.
    public func noteWorktrees(_ roots: [String: RepoRoots.Root]) {
        var noted = worktrees
        for (folder, root) in roots {
            if case .repo = root { noted[folder] = root.place }
        }
        guard noted != worktrees else { return }
        worktrees = noted
        save()
    }

    /// Append any project not seen before; everyone else keeps their place. A repo whose worktree has a place goes
    /// just before it: that is where its group already shows.
    public func noteProjects(_ paths: [String]) {
        var order = projectOrder
        for path in paths {
            let canonical = ProjectPath.canonical(path)
            if !order.contains(canonical) {
                order.insert(canonical, at: order.firstIndex { worktrees[$0]?.repo == canonical } ?? order.endIndex)
            }
        }
        guard order != projectOrder else { return }
        projectOrder = order
        save()
    }

    /// The folders in use at start: `sessionPaths` (live sessions and restorable sessions) plus every
    /// filed project's folder, standardized — a filing is kept, and so is its order slot and its
    /// collapse state, until the terminal it names is truly dismissed, not merely un-live at start.
    public static func inUseProjects(sessionPaths: Set<String>, filed: [String: String]) -> Set<String> {
        let canonicalSessions = Set(sessionPaths.map { ProjectPath.canonical($0) })
        let canonicalFiled = Set(filed.values.map { ProjectPath.canonical($0) })
        return canonicalSessions.union(canonicalFiled)
    }

    /// Forget folders that no longer have a live session or a restorable one, in them or in a worktree of theirs. Run
    /// once at launch.
    public func prune(keeping paths: Set<String>) {
        let inUse = Set(paths.map { ProjectPath.canonical($0) })
        let trees = worktrees.filter { inUse.contains($0.key) }
        let canonicalPaths = inUse.union(trees.values.map(\.repo))
        let order = projectOrder.filter { canonicalPaths.contains($0) }
        let overrides = expandOverrides.filter { canonicalPaths.contains($0.key) }
        let viewports = boardViewports.filter { key, _ in
            let project = key.split(separator: "#").first.map(String.init) ?? key
            return canonicalPaths.contains(project)
        }
        guard order != projectOrder || overrides != expandOverrides || viewports != boardViewports || trees != worktrees else { return }
        worktrees = trees
        projectOrder = order
        expandOverrides = overrides
        boardViewports = viewports
        save()
    }

    public func setExpanded(_ path: String, _ expanded: Bool) {
        let canonical = ProjectPath.canonical(path)
        guard expandOverrides[canonical] != expanded else { return }
        expandOverrides[canonical] = expanded
        save()
    }

    /// A project that just turned coral expands, overriding a manual collapse. One that stays
    /// coral is left alone, so collapsing it by hand sticks until it next turns coral.
    public func noteCoral(_ paths: Set<String>) {
        let canonicalPaths = Set(paths.map { ProjectPath.canonical($0) })
        let newlyCoral = canonicalPaths.subtracting(coralProjects)
        coralProjects = canonicalPaths
        var changed = false
        for path in newlyCoral where expandOverrides[path] != true {
            expandOverrides[path] = true
            changed = true
        }
        if changed { save() }
    }

    /// The project holding the open terminal. Moving into one marks it open, so it opens and stays
    /// open after the agent on screen closes — and a collapse the user makes afterwards sticks
    /// until they leave and come back.
    public func noteSelectedProject(_ path: String?) {
        let canonical = path.map { ProjectPath.canonical($0) }
        guard canonical != selectedProject else { return }
        selectedProject = canonical
        // Mark it open rather than clearing its override: cleared, the project would stay open
        // only while it held the selection, and closing the agent on screen would snap it shut.
        guard let canonical, expandOverrides[canonical] != true else { return }
        expandOverrides[canonical] = true
        save()
    }

    public func isOpen(_ section: Section) -> Bool {
        openSections.contains(section)
    }

    public func toggle(_ section: Section) {
        if openSections.contains(section) {
            openSections.remove(section)
        } else {
            openSections.insert(section)
        }
        save()
    }

    private func save() {
        let stored = Stored(projectOrder: projectOrder, expandOverrides: expandOverrides, openSections: openSections, boardViewports: boardViewports.isEmpty ? nil : boardViewports, terminalProjects: terminalProjects.isEmpty ? nil : terminalProjects, openApps: openAppsByProject.isEmpty ? nil : openAppsByProject, splits: splitsByProject.isEmpty ? nil : StoredSplits(splitsByProject), windows: tornOff.isEmpty ? nil : StoredWindows(tornOff.windows), labels: labels.isEmpty ? nil : labels, acceptsPermissions: acceptingProjects.isEmpty ? nil : acceptingProjects.sorted(), worktrees: worktrees.isEmpty ? nil : worktrees)
        do {
            defaults.set(try JSONEncoder().encode(stored), forKey: Self.key)
        } catch {
            NSLog("[linkC] sidebar state could not be saved — %@", String(describing: error))
        }
    }

    /// Where this project's Board was last looked at. Personal, kept on this Mac only.
    public func boardViewport(for path: String) -> BoardViewport? {
        boardViewports[Self.canonicalViewportKey(path)]
    }

    public func setBoardViewport(_ viewport: BoardViewport, for path: String) {
        let canonicalKey = Self.canonicalViewportKey(path)
        guard boardViewports[canonicalKey] != viewport else { return }
        boardViewports[canonicalKey] = viewport
        save()
    }

    /// The app tabs open in this project, in the order they were opened.
    public func openApps(in project: String) -> [OpenApp] {
        openAppsByProject[ProjectPath.canonical(project)] ?? []
    }

    public func openApp(_ app: OpenApp, in project: String) {
        let key = ProjectPath.canonical(project)
        var apps = openAppsByProject[key] ?? []
        guard !apps.contains(where: { $0.folder == app.folder }) else { return }
        apps.append(app)
        openAppsByProject[key] = apps
        save()
    }

    public func closeApp(folder: String, in project: String) {
        let key = ProjectPath.canonical(project)
        let target = (folder as NSString).standardizingPath
        guard var apps = openAppsByProject[key], apps.contains(where: { $0.folder == target }) else { return }
        apps.removeAll { $0.folder == target }
        openAppsByProject[key] = apps.isEmpty ? nil : apps
        save()
    }

    /// The project's split, if it has one.
    public func split(for project: String) -> ProjectSplit? {
        splitsByProject[ProjectPath.canonical(project)]
    }

    public func setSplit(_ split: ProjectSplit, for project: String) {
        let key = ProjectPath.canonical(project)
        guard splitsByProject[key] != split else { return }
        splitsByProject[key] = split
        save()
    }

    public func clearSplit(for project: String) {
        guard splitsByProject.removeValue(forKey: ProjectPath.canonical(project)) != nil else { return }
        save()
    }

    /// The canonical paths of every project with a stored split.
    public var projectsWithSplits: [String] { splitsByProject.keys.sorted() }

    public func setTornOff(_ tornOff: TornOff) {
        guard self.tornOff != tornOff else { return }
        self.tornOff = tornOff
        save()
    }
}
