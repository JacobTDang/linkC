import Foundation

/// A section of the left column: the project tree, one of the inspector's own sections, or a mod's
/// `$.inspector.section`.
public enum LeftSection: Hashable, Sendable, Identifiable {
    case tree
    /// The session's header: its state, project, agent, what it is doing, its folder and cache time.
    case session
    case usage
    case tasks
    /// `in this repo`: the other sessions of the session's repo.
    case repo
    /// A mod's inspector section, by its `ModSurface.id`.
    case mod(String)

    /// The built-in sections, in their own order.
    public static let builtIns: [LeftSection] = [.tree, .session, .usage, .tasks, .repo]

    /// The sections a column nobody has changed leaves out, so it starts as the projects, the usage meters and
    /// a session's open tasks. Settings > Layout turns each of them on.
    public static let hiddenByDefault: [LeftSection] = [.session, .repo]

    private static let modPrefix = "mod:"

    /// What Settings saves for the section.
    public var key: String {
        switch self {
        case .tree: return "tree"
        case .session: return "session"
        case .usage: return "usage"
        case .tasks: return "tasks"
        case .repo: return "repo"
        case .mod(let id): return Self.modPrefix + id
        }
    }

    public var id: String { key }

    public init?(key: String) {
        if let builtIn = Self.builtIns.first(where: { $0.key == key }) {
            self = builtIn
        } else if key.hasPrefix(Self.modPrefix), key.count > Self.modPrefix.count {
            self = .mod(String(key.dropFirst(Self.modPrefix.count)))
        } else {
            return nil
        }
    }

    /// The tree can't be hidden: the column would have nothing to open a session from.
    public var isHidable: Bool { self != .tree }
}

/// The left column's sections in the order and with the hiding Settings > Layout saved. Pure.
public enum LeftColumnLayout {
    /// `available` (in their own order) with the ones `order` names first, in its order, and the rest after.
    /// A saved key for a section not available now is skipped.
    public static func ordered(_ available: [LeftSection], order: [String]) -> [LeftSection] {
        let saved = order.compactMap(LeftSection.init(key:)).filter(available.contains)
        return saved + available.filter { !saved.contains($0) }
    }

    /// What the column shows: `ordered`, less the hidden sections. The tree always shows.
    public static func shown(_ available: [LeftSection], order: [String], hidden: [String]) -> [LeftSection] {
        ordered(available, order: order).filter { !$0.isHidable || !hidden.contains($0.key) }
    }

    /// The order to save after moving `section` `offset` places (-1 up, +1 down) among `available`. Past an
    /// end nothing moves. Saved keys of sections not available now keep their place after the rest.
    public static func moving(_ section: LeftSection, by offset: Int, in available: [LeftSection],
                              order: [String]) -> [String] {
        var sections = ordered(available, order: order)
        let absent = order.filter { key in !sections.contains { $0.key == key } }
        if let index = sections.firstIndex(of: section), sections.indices.contains(index + offset) {
            sections.swapAt(index, index + offset)
        }
        return sections.map(\.key) + absent
    }
}

extension LeftColumnLayout {
    /// The sections the left column has for `content`, in their own order: the tree, then each inspector
    /// section with something to show, then `mods` (the `ModSurface.id`s of the mods' inspector sections).
    /// With no session this is what the overview shows: usage and open tasks.
    public static func available(_ content: InspectorContent, mods: [String]) -> [LeftSection] {
        var sections: [LeftSection] = [.tree]
        if content.header != nil { sections.append(.session) }
        if !content.usage.isEmpty { sections.append(.usage) }
        if !content.tasks.isEmpty { sections.append(.tasks) }
        if !content.repo.isEmpty || content.repoProblem != nil { sections.append(.repo) }
        return sections + mods.map(LeftSection.mod)
    }
}
