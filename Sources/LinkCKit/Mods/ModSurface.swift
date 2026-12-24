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
        /// One line in the system bar, at the top.
        case topBar = "top bar"
        /// A section of the mod canvas, the right column.
        case canvas

        /// The permission a mod needs to add one.
        var permission: ModPermission {
            switch self {
            case .tab: return .tab
            case .inspector: return .inspector
            case .sidebar: return .sidebar
            case .bar, .topBar: return .bar
            case .canvas: return .canvas
            }
        }

        /// Whether it is a bar's line, which holds only what fits one.
        var isLine: Bool { self == .bar || self == .topBar }
    }

    public let mod: ModID
    public let kind: Kind
    /// The id the mod gave it, unique among the mod's surfaces of this kind.
    public let surfaceID: String
    /// The tab's name or the section's header; empty for a bar's line.
    public let title: String
    /// The mod's name beside a section's title, unless the title says it already.
    public var qualifier: String? {
        func letters(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
        return letters(title) == letters(mod.name) ? nil : mod.name
    }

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
    /// What changes while the mod runs.
    public let page: ModWebPage

    init(files: [String: Data], page: ModWebPage) {
        generation = UUID()
        self.files = files
        self.page = page
    }

    /// The files and the page belong to the generation, so it alone says which content this is.
    public static func == (a: ModWebContent, b: ModWebContent) -> Bool { a.generation == b.generation }
}

/// One file explicitly registered by its mod for its own web view.
public struct ModWebMedia: Equatable, Sendable {
    public struct Version: Equatable, Sendable {
        public let size: Int
        public let inode: UInt64
        public let modifiedSeconds: Int64
        public let modifiedNanoseconds: Int64
        init(_ info: stat) {
            size = Int(info.st_size)
            inode = UInt64(info.st_ino)
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        }
    }
    public let path: String
    public let root: String
    public let mime: String
    public init(path: String, root: String, mime: String) {
        self.path = path
        self.root = root
        self.mime = mime
    }

    /// Read only from a regular file still contained in the mod's scope.
    public func size() throws -> Int {
        try version().size
    }

    public func version() throws -> Version {
        try ModFiles.withRegularFile(URL(fileURLWithPath: path), in: URL(fileURLWithPath: root), limit: 256 * 1024 * 1024) { _, info in Version(info) }
    }

    public func chunk(offset: Int, count: Int, expected: Version? = nil) throws -> Data {
        guard offset >= 0, count > 0, count <= 1024 * 1024 else { throw ModFailure(message: "invalid media range") }
        return try ModFiles.withRegularFile(URL(fileURLWithPath: path), in: URL(fileURLWithPath: root), limit: 256 * 1024 * 1024) { fd, info in
            if let expected, Version(info) != expected { throw ModFailure(message: "media changed during playback") }
            var bytes = [UInt8](repeating: 0, count: count)
            let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, off_t(offset)) }
            guard n >= 0 else { throw ModFailure(message: "could not read media") }
            return Data(bytes.prefix(n))
        }
    }
}
