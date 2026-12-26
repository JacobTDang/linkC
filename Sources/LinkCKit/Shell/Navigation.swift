import AppKit

/// Which way through the history a move went.
public enum NavigationMove: Equatable, Sendable {
    case back, forward

    /// The way from `last` to a place the user picked, by where the two are in `order`: back to one that comes
    /// before it, forward to any other.
    public static func pick(_ id: String?, after last: String?, in order: [String]) -> NavigationMove {
        guard let id, let last, let to = order.firstIndex(of: id), let from = order.firstIndex(of: last) else { return .forward }
        return to < from ? .back : .forward
    }
}

/// Browser-style in-memory history. Moving through it never creates a visit; a later explicit visit
/// replaces everything ahead of the current entry.
public struct NavigationHistory<Entry: Equatable & Sendable>: Sendable {
    public static var defaultLimit: Int { 50 }

    private let limit: Int
    private var entries: [Entry] = []
    private var currentIndex: Int?
    /// The way the current entry was reached; nil before the first.
    public private(set) var lastMove: NavigationMove?
    /// How the current entry comes in: another style than the entry before it, picked once for each move.
    public private(set) var lastStyle = Motion.Style.slide
    private let pickStyle: @Sendable ([Motion.Style]) -> Motion.Style
    public var current: Entry? { currentIndex.map { entries[$0] } }

    /// `pickStyle` chooses one of the styles it is given, which are never none.
    public init(limit: Int = Self.defaultLimit,
                pickStyle: @escaping @Sendable ([Motion.Style]) -> Motion.Style = { $0.randomElement()! }) {
        precondition(limit > 0, "navigation history limit must be positive")
        self.limit = limit
        self.pickStyle = pickStyle
    }

    private mutating func moved(_ move: NavigationMove) {
        let last = lastMove == nil ? nil : lastStyle
        lastMove = move
        lastStyle = pickStyle(Motion.Style.allCases.filter { $0 != last })
    }

    public mutating func visit(_ entry: Entry, move: NavigationMove = .forward) {
        if let currentIndex, entries[currentIndex] == entry { return }
        if let currentIndex, currentIndex + 1 < entries.count {
            entries.removeSubrange((currentIndex + 1)...)
        }
        entries.append(entry)
        if entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
        currentIndex = entries.endIndex - 1
        moved(move)
    }

    public mutating func back(where isAlive: (Entry) -> Bool) -> Entry? {
        guard let currentIndex else { return nil }
        var candidate = currentIndex - 1
        while candidate >= entries.startIndex {
            let entry = entries[candidate]
            if isAlive(entry) {
                self.currentIndex = candidate
                moved(.back)
                return entry
            }
            candidate -= 1
        }
        return nil
    }

    public mutating func forward(where isAlive: (Entry) -> Bool) -> Entry? {
        guard let currentIndex else { return nil }
        var candidate = currentIndex + 1
        while candidate < entries.endIndex {
            let entry = entries[candidate]
            if isAlive(entry) {
                self.currentIndex = candidate
                moved(.forward)
                return entry
            }
            candidate += 1
        }
        return nil
    }
}

/// Picks the attention row after the selected one, wrapping at the end. A selection outside the
/// current queue starts at the queue's first (oldest) row.
public enum AttentionCycler {
    public static func nextID(in orderedIDs: [String], currentSelection: String?) -> String? {
        guard !orderedIDs.isEmpty else { return nil }
        guard let currentSelection, let index = orderedIDs.firstIndex(of: currentSelection) else {
            return orderedIDs[0]
        }
        return orderedIDs[(index + 1) % orderedIDs.count]
    }
}

/// Everything the panel can put in its center, expressed without app views or controllers.
public enum NavigationDestination: Equatable, Sendable {
    case session(String)
    case screen(PanelScreen)
    case board(project: String)
    case app(id: String, project: String, folder: String, name: String)
    case modTab(surfaceID: String, project: String)
    /// The project's split with the focus on `pane`: each pane is a place of its own. nil when none is live.
    case split(project: String, pane: String?)
    case browser(project: String)

    /// Whether this destination is not a Board, or its project's Board still appears in the strip.
    public func isBoardAvailable(_ boardAdded: (String) -> Bool) -> Bool {
        guard case .board(let project) = self else { return true }
        return boardAdded(project)
    }
}

/// The three app-wide Option shortcuts. Matching key positions keeps them stable across keyboard layouts.
public enum NavigationShortcut {
    public enum Action: Equatable, Sendable {
        case back
        case attention
        case forward
    }

    public static let hints = [
        KeyHint(keys: "⌥A", label: "back", press: nil),
        KeyHint(keys: "⌥S", label: "attention", press: nil),
        KeyHint(keys: "⌥D", label: "forward", press: nil),
    ]

    public static func action(modifiers: NSEvent.ModifierFlags, keyCode: UInt16) -> Action? {
        guard modifiers.intersection([.command, .shift, .option, .control]) == .option else { return nil }
        switch keyCode {
        case 0: return .back       // kVK_ANSI_A
        case 1: return .attention  // kVK_ANSI_S
        case 2: return .forward    // kVK_ANSI_D
        default: return nil
        }
    }
}
