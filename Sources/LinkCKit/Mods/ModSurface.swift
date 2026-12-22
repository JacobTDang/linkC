import Foundation

/// A place on linkC's screen a mod draws in, as the host last drew it.
public struct ModSurface: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        /// A tab in the project's tab strip.
        case tab
        /// A section of the inspector, under the built-in ones.
        case inspector
        /// A block under the project's rows in the left column.
        case sidebar
        /// One line in the bottom bar.
        case bar
        /// A section of the mod canvas, the right column.
        case canvas

        /// The permission a mod needs to add one.
        var permission: ModPermission {
            switch self {
            case .tab: return .tab
            case .inspector: return .inspector
            case .sidebar: return .sidebar
            case .bar: return .bar
            case .canvas: return .canvas
            }
        }
    }

    public let mod: ModID
    public let kind: Kind
    /// The id the mod gave it, unique among the mod's surfaces of this kind.
    public let surfaceID: String
    /// The tab's name or the section's header; empty for a bar widget.
    public let title: String
    public let elements: [ModElement]
    /// Immutable, trusted assets for a web tab, if this is one.
    public let web: ModWebContent?

    public init(mod: ModID, kind: Kind, surfaceID: String, title: String, elements: [ModElement], web: ModWebContent? = nil) {
        self.mod = mod
        self.kind = kind
        self.surfaceID = surfaceID
        self.title = title
        self.elements = elements
        self.web = web
    }

    /// Unique across mods and kinds.
    public var id: String { "\(web == nil ? "" : "web:")\(mod.id)#\(kind.rawValue)#\(surfaceID)" }

    /// Whether the surface shows while `project` is the one selected: a user mod's always, a repo mod's only
    /// for its own project.
    public func shows(in project: String?) -> Bool {
        guard let owner = mod.scope.project else { return true }
        return owner == project.map(ProjectPath.canonical)
    }
}

/// Bytes from the same snapshot that was trusted. A new generation destroys the old web view.
public struct ModWebContent: Equatable, Sendable {
    public let generation: UUID
    public let files: [String: Data]

    public init(generation: UUID = UUID(), files: [String: Data]) {
        self.generation = generation
        self.files = files
    }
}
