import Foundation

/// A project's split: the terminals and mod tabs shown together in its Split tab, laid out as the user
/// built them (`SplitTree`), and which one has the keyboard. Members are linkC terminal ids (session ids or
/// shell terminal ids) and mod tab ids (`ProjectTabs.modTabID`), and are the project's live ones: a terminal
/// that ends, or a tab its mod no longer draws, drops out. Only a terminal is ever the selection: a mod tab
/// can have the split's focus, but the selection stays on a terminal pane. A session linkC relaunches at
/// start-up keeps its id and so rejoins; one restored later from `+ new` > Restore earlier is a new session,
/// not in the split. A member joining is placed by `SplitTree.inserting`, and one leaving gives its room to its
/// siblings. Pure value type.
public struct ProjectSplit: Codable, Equatable, Sendable {
    public enum Refusal: Error, Equatable {
        /// The split already holds `SplitLayout.maxPanes` terminals.
        case full
        /// The terminal dropped on is not in this split.
        case targetNotInSplit
        /// The project's split is showing (two or more live members) and the terminal dropped on is not
        /// one of its panes. Replacing a split the user is looking at would lose it without asking.
        case splitAlreadyShowing
        /// The dragged terminal or the one it was dropped on is not one of the project's terminals.
        case notSplittable
        /// A terminal was dropped on itself, which splits nothing.
        case onItself
        /// Neither a split nor another pane is on screen to open one beside.
        case nothingBeside
    }

    /// The panes and their sizes; nil when the split holds no terminal.
    public private(set) var layout: SplitTree?
    public private(set) var focused: String?
    /// The width the user gave the panes (`SizedSplit.columnWidth`), nil while they gave none. Panes that come and go
    /// leave the others as wide as they were.
    public private(set) var columnWidth: Double?

    /// The terminals, in the order a reader meets the panes.
    public var members: [String] { layout?.leaves ?? [] }

    public init(layout: SplitTree? = nil, focused: String? = nil, columnWidth: Double? = nil) {
        if let leaves = layout?.leaves {
            precondition(Set(leaves).count == leaves.count, "a split names a terminal twice: \(leaves)")
        }
        self.layout = layout
        self.focused = focused
        self.columnWidth = (layout?.columns ?? 0) > 1 ? columnWidth : nil
    }

    /// This split laid out as `next`, made from its layout by panes that came or went.
    private func laidOut(as next: SplitTree?, focused: String?) -> ProjectSplit {
        ProjectSplit(layout: next, focused: focused, columnWidth: next?.columnWidth(after: layout, columnWidth))
    }

    /// `members` laid out as the even grid older builds showed (`SplitTree.grid`).
    public init(members: [String], focused: String? = nil) {
        self.init(layout: SplitTree.grid(members), focused: focused)
    }

    private enum CodingKeys: String, CodingKey { case members, focused, layout, columnWidth, sizes }

    /// A stored split is repaired as it is read: duplicate members would put one terminal in two panes,
    /// more than `SplitLayout.maxPanes` would not fit, and a focus that names no member would leave no
    /// pane with the keyboard. The layout is read from `layout`; a split an older build stored has none,
    /// and shows the grid it showed there, with the `sizes` it stored when they fit. A layout that names
    /// a pane twice, or a terminal that is not a member, loses that pane; one that is unreadable or
    /// misses a member is rebuilt as the even grid. Anything repaired is logged.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let stored = try container.decode([String].self, forKey: .members)
        let storedFocus = try container.decodeIfPresent(String.self, forKey: .focused)
        var seen: Set<String> = []
        let members = Array(stored.filter { seen.insert($0).inserted }.prefix(SplitLayout.maxPanes))
        var focused = storedFocus
        if let current = focused, !members.contains(current) { focused = members.first }
        if members != stored || focused != storedFocus {
            NSLog("[linkC] a stored split had duplicate or surplus members, or a focus outside them — repaired from %@ (focused %@) to %@ (focused %@)",
                  stored.joined(separator: ","), storedFocus ?? "none", members.joined(separator: ","), focused ?? "none")
        }
        let layout = container.contains(.layout)
            ? Self.storedLayout(in: container, members: members)
            : Self.oldGrid(in: container, members: members, repaired: members != stored)
        self.init(layout: layout, focused: focused, columnWidth: Self.storedWidth(in: container))
    }

    /// A width that can't be read or is none costs the user the sizes, not the split.
    private static func storedWidth(in container: KeyedDecodingContainer<CodingKeys>) -> Double? {
        do {
            guard let width = try container.decodeIfPresent(Double.self, forKey: .columnWidth) else { return nil }
            if width > 0, width.isFinite { return width }
            NSLog("[linkC] a stored split's column width is %f, so its panes get their usual widths", width)
        } catch {
            NSLog("[linkC] a stored split's column width is unreadable, so its panes get their usual widths: %@", "\(error)")
        }
        return nil
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        // The members as well as the layout, so an older build still reads the split, as its even grid.
        try container.encode(members, forKey: .members)
        try container.encodeIfPresent(focused, forKey: .focused)
        try container.encodeIfPresent(layout, forKey: .layout)
        try container.encodeIfPresent(columnWidth, forKey: .columnWidth)
    }

    /// The stored layout, repaired to hold each of `members` once.
    private static func storedLayout(in container: KeyedDecodingContainer<CodingKeys>, members: [String]) -> SplitTree? {
        let tree: SplitTree
        do {
            tree = try container.decode(SplitTree.self, forKey: .layout)
        } catch {
            NSLog("[linkC] a stored split's layout is unreadable, so it shows as an even grid: %@", "\(error)")
            return SplitTree.grid(members)
        }
        let memberSet = Set(members)
        var seen: Set<String> = []
        let kept = tree.filtered { memberSet.contains($0) && seen.insert($0).inserted }
        if kept?.leaves != tree.leaves {
            NSLog("[linkC] a stored split's layout named a pane twice or a terminal outside its members — panes %@ repaired to %@",
                  tree.leaves.joined(separator: ","), kept?.leaves.joined(separator: ",") ?? "none")
        }
        guard let kept, Set(kept.leaves) == memberSet else {
            if !members.isEmpty {
                NSLog("[linkC] a stored split's layout is missing some of %@, so it shows as an even grid",
                      members.joined(separator: ","))
            }
            return SplitTree.grid(members)
        }
        return kept
    }

    /// The grid an older build showed `members` in, sized by the `sizes` it stored when they fit them.
    private static func oldGrid(in container: KeyedDecodingContainer<CodingKeys>, members: [String],
                                repaired: Bool) -> SplitTree? {
        var sizes: OldGridSizes?
        do {
            sizes = try container.decodeIfPresent(OldGridSizes.self, forKey: .sizes)
        } catch {
            NSLog("[linkC] a stored split's pane sizes were unreadable, so its grid evens out: %@", "\(error)")
        }
        if sizes != nil, repaired {
            NSLog("[linkC] a stored split's members were repaired, so its pane sizes are dropped and its grid evens out")
            sizes = nil
        }
        if let made = sizes?.paneCount, made != members.count {
            NSLog("[linkC] a stored split's pane sizes were made for %ld panes and it holds %ld, so its grid evens out",
                  made, members.count)
            sizes = nil
        }
        return SplitTree.grid(members, rowShares: sizes?.rows, columnShares: sizes?.columns)
    }

    /// `id` dropped on `edge` of the member `target`. A member already in the split moves: it leaves its
    /// place first. A new one joins, unless the split is full. Either way it splits `target`
    /// (`SplitTree.inserting`). The dropped terminal gets the focus, unless it is dropped on itself,
    /// which returns the split unchanged.
    public func adding(_ id: String, onto target: String, edge: SplitEdge) throws -> ProjectSplit {
        guard let layout, layout.contains(target) else { throw Refusal.targetNotInSplit }
        guard id != target else { return self }
        let moving = layout.contains(id)
        if !moving, members.count >= SplitLayout.maxPanes { throw Refusal.full }
        // Out first, so that the widths kept are the others' and not its own. The target stays, so that leaves a tree.
        let base = moving ? layout.pruned(to: Set(members).subtracting([id]))! : layout
        let next = base.inserting(id, onto: target, edge: edge)
        return ProjectSplit(layout: next, focused: id, columnWidth: next.columnWidth(after: base, base.columnWidth(after: layout, columnWidth)))
    }

    /// The split a drop of `id` on `edge` of `target` leaves. Both terminals must be in `splittable`,
    /// the project's own live ones. The `existing` split counts only its `splittable` members, so the
    /// cap and the drop's position match the split the user sees. `target` in it: `id` joins or moves
    /// there. `target` outside it: a new split from `target` — unless the existing one is showing
    /// (two or more live members), which is refused rather than replaced. A terminal dropped on itself
    /// is refused: there is nothing to split.
    public static func dropping(
        _ id: String, onto target: String, edge: SplitEdge, into existing: ProjectSplit?, splittable: Set<String>
    ) throws -> ProjectSplit {
        guard id != target else { throw Refusal.onItself }
        guard splittable.contains(id), splittable.contains(target) else { throw Refusal.notSplittable }
        let live = existing?.pruned(keeping: splittable) ?? ProjectSplit()
        let base: ProjectSplit
        if live.members.contains(target) {
            base = live
        } else if live.isActive(liveIDs: splittable) {
            throw Refusal.splitAlreadyShowing
        } else {
            base = ProjectSplit(members: [target], focused: target)
        }
        return try base.adding(id, onto: target, edge: edge)
    }

    /// The split that opening `id` beside what is on screen leaves, with `id` at its right end and focused.
    /// `onScreen` is the project's tab on screen, nil when that is no pane (its split, the Board). With no split
    /// showing, one starts from `onScreen`; an `onScreen` outside the split there is joins it first, so what the
    /// user looks at stays in sight, unless the split has room for one pane only. Only `splittable` members count, as in
    /// `dropping`.
    public static func opening(_ id: String, beside onScreen: String?, into existing: ProjectSplit?,
                               splittable: Set<String>) throws -> ProjectSplit {
        guard splittable.contains(id) else { throw Refusal.notSplittable }
        let live = existing?.pruned(keeping: splittable) ?? ProjectSplit()
        let showing = live.isActive(liveIDs: splittable) ? live.layout : nil
        guard showing?.contains(id) != true else { return live.focusing(id) }
        let beside = onScreen.flatMap { splittable.contains($0) && $0 != id ? $0 : nil }
        let base: SplitTree
        switch (showing, beside) {
        case (let tree?, let pane?):
            base = tree.contains(pane) || tree.leaves.count + 2 > SplitLayout.maxPanes ? tree : tree.appending(pane)
        case (let tree?, nil): base = tree
        case (nil, let pane?): base = .leaf(pane)
        case (nil, nil): throw Refusal.nothingBeside
        }
        guard base.leaves.count < SplitLayout.maxPanes else { throw Refusal.full }
        return live.laidOut(as: base.appending(id), focused: id)
    }

    /// Whether to offer opening `id` beside what is on screen: not for the tab on screen, a pane of the split
    /// showing, or where there is nothing to open it beside. A full split offers it, and refuses with the reason.
    public static func offersBeside(_ id: String, onScreen: String?, in existing: ProjectSplit?,
                                    splittable: Set<String>) -> Bool {
        guard splittable.contains(id), id != onScreen else { return false }
        if let existing, existing.isActive(liveIDs: splittable) { return !existing.members.contains(id) }
        return onScreen.map(splittable.contains) ?? false
    }

    /// `id` taken out: its siblings share its room (`SplitTree.pruned(to:)`). A focused member hands the
    /// focus to the one that takes its place, or to the one before it when it was last.
    public func removing(_ id: String) -> ProjectSplit {
        guard let index = members.firstIndex(of: id) else { return self }
        let next = layout?.pruned(to: Set(members).subtracting([id]))
        let left = next?.leaves ?? []
        var focus = focused
        if focused == id { focus = left.isEmpty ? nil : left[min(index, left.count - 1)] }
        return laidOut(as: next, focused: focus)
    }

    public func focusing(_ id: String) -> ProjectSplit {
        guard members.contains(id) else { return self }
        return ProjectSplit(layout: layout, focused: id, columnWidth: columnWidth)
    }

    /// Only the members in `ids` — the project's live terminals and mod tabs — and, until `modTabsKnown`
    /// (linkC has loaded its mods), every mod tab too: one whose mod has not drawn yet is not judged gone.
    public func pruned(keeping ids: Set<String>, modTabsKnown: Bool) -> ProjectSplit {
        pruned(keeping: modTabsKnown ? ids : ids.union(members.filter(ProjectTabs.isModTab)))
    }

    /// Only the members in `ids` — the project's live terminals and mod tabs — each pane left keeping its
    /// size relative to its neighbours. A focused pane that goes hands the focus to its neighbour.
    public func pruned(keeping ids: Set<String>) -> ProjectSplit {
        laidOut(as: layout?.pruned(to: ids), focused: memberNearestFocus(where: ids.contains))
    }

    /// The focused member when it `fits`, else the nearest after it that does, else before it, as `removing(_:)`
    /// hands the focus on: in a row that scrolls, the first pane can be far from where the user works. With no
    /// focus, the first that fits.
    private func memberNearestFocus(where fits: (String) -> Bool) -> String? {
        let members = members
        guard let focused, let index = members.firstIndex(of: focused) else { return members.first(where: fits) }
        return members[index...].first(where: fits) ?? members[..<index].last(where: fits)
    }

    /// The layout the Split tab shows: the stored one pruned to the members in `liveIDs`, so a member that
    /// is not live (still relaunching) leaves no hole. The stored layout keeps it for when it is back.
    public func liveLayout(in liveIDs: Set<String>) -> SplitTree? {
        layout?.pruned(to: liveIDs)
    }

    /// The split with the sizes of `shown`, a resized copy of the layout its `liveIDs` show, carried back
    /// into the stored layout (`SplitTree.grafting`), so that pruned again it shows the same. nil when the layout on screen has changed shape
    /// since (a pane ended mid-drag): `shown` fits nothing on screen.
    public func resized(_ shown: SizedSplit, liveIDs: Set<String>) -> ProjectSplit? {
        guard let layout, let live = layout.pruned(to: liveIDs), live.hasSameShape(as: shown.tree) else { return nil }
        let next = layout.grafting(shown.tree, keeping: liveIDs)
        // One column fills its window and has no width to tell: the others get theirs back when they are.
        guard live.columns > 1 else { return ProjectSplit(layout: next, focused: focused, columnWidth: columnWidth) }
        // What a width of 1 here is once the members that are not live are out.
        let scale = next.pruned(to: liveIDs)?.columnWidth(after: next, 1) ?? 1
        return ProjectSplit(layout: next, focused: focused, columnWidth: shown.columnWidth.map { $0 / scale })
    }

    public func liveMembers(in liveIDs: Set<String>) -> [String] {
        members.filter { liveIDs.contains($0) }
    }

    /// The live member with the keyboard: the focused one if it is live, else the live one nearest it.
    public func focusedLive(in liveIDs: Set<String>) -> String? {
        memberNearestFocus(where: liveIDs.contains)
    }

    /// The live member to select when the split shows: the focused one when it can be selected (a terminal,
    /// as `selectable` says), else the nearest live one that can. nil when no live member can: a split of mod
    /// tabs alone.
    public func selectionTarget(in liveIDs: Set<String>, selectable: (String) -> Bool) -> String? {
        memberNearestFocus { liveIDs.contains($0) && selectable($0) }
    }

    /// Whether there is a split to show: two or more live members.
    public func isActive(liveIDs: Set<String>) -> Bool {
        liveMembers(in: liveIDs).count >= 2
    }

    /// The project whose split opens when terminal `id` is opened from outside its tab strip (a
    /// sidebar row, a notification): the one whose split holds `id` live and is active. `liveIDs`
    /// gives a project's live terminals. nil when no active split holds it.
    public static func project(opening id: String, in splits: [String: ProjectSplit],
                               liveIDs: (String) -> Set<String>) -> String? {
        // Sorted, so the answer never depends on dictionary order; a terminal is live in one project anyway.
        splits.keys.sorted().first { project in
            guard let split = splits[project], split.members.contains(id) else { return false }
            let live = liveIDs(project)
            return live.contains(id) && split.isActive(liveIDs: live)
        }
    }

    /// Which project's split shows once `selected` is the selected terminal. `current` is the split
    /// showing now; `opened` is what the user just opened (a sidebar row, a notification), nil when
    /// the selection moved by itself. A member of the showing split keeps it. Otherwise the split
    /// holding `selected` opens, but only when the user opened `selected` itself — not a terminal
    /// that turned out to select nothing — and not from its own tab chip (`fullSize`).
    public static func showing(selected: String?, opened: String?, current: String?, fullSize: Bool,
                               splits: [String: ProjectSplit], liveIDs: (String) -> Set<String>) -> String? {
        guard let selected else { return nil }
        if let current, splits[current]?.members.contains(selected) == true { return current }
        guard !fullSize, opened == selected else { return nil }
        return project(opening: selected, in: splits, liveIDs: liveIDs)
    }

    /// Whether it can still be a split: two or more members, live or not. Below that there is nothing
    /// worth keeping.
    public var isViable: Bool { members.count >= 2 }

    /// What a showing split needs once its members or the selection changed: whether the split still
    /// has two live panes, and which live member to select when `selected` is not one of them. Only a
    /// member `selectable` allows (a terminal, not a mod tab) is ever picked.
    /// A pane that was just taken out is no longer a member, so it never counts as the selection.
    public func repair(selected: String?, liveIDs: Set<String>, selectable: (String) -> Bool = { _ in true }) -> Repair {
        let live = liveMembers(in: liveIDs)
        if let selected, live.contains(selected) {
            return Repair(keepsGrid: live.count >= 2, select: nil)
        }
        return Repair(keepsGrid: live.count >= 2, select: selectionTarget(in: liveIDs, selectable: selectable))
    }

    public struct Repair: Equatable, Sendable {
        /// Two or more live members are left to show side by side.
        public let keepsGrid: Bool
        /// The live member to select, or nil when the selection can stay (or nothing is live).
        public let select: String?
    }
}

/// The sizes an older build stored for its even grid: each row's share of the height, and per row each
/// pane's share of its width. Read only to carry them into the layout that replaces them, and only when
/// they describe that grid: a pane count it lays out, share lists of the lengths its rows give, and
/// positive shares that add up to 1 within `SplitTree.tolerance`.
private struct OldGridSizes: Decodable {
    let paneCount: Int
    let rows: [Double]
    let columns: [[Double]]

    private enum CodingKeys: String, CodingKey { case paneCount, rows, columns }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        paneCount = try container.decode(Int.self, forKey: .paneCount)
        rows = try container.decode([Double].self, forKey: .rows)
        columns = try container.decode([[Double]].self, forKey: .columns)
        let layout = SplitTree.gridRows(for: paneCount)
        guard (2...SplitLayout.maxPanes).contains(paneCount), rows.count == layout.count,
              columns.map(\.count) == layout, ([rows] + columns).allSatisfy(SplitTree.isShareList) else {
            throw DecodingError.dataCorrupted(.init(
                codingPath: decoder.codingPath,
                debugDescription: "rows \(rows) and columns \(columns) don't describe a grid of \(paneCount) panes"))
        }
    }
}
