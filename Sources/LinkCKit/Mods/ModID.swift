import Foundation

/// Where a mod comes from, and so where it applies.
public enum ModScope: Hashable, Sendable {
    /// In `~/Library/Application Support/linkC/mods/<name>/`: active everywhere, trusted by being installed.
    case user
    /// In `<project>/.linkc/mods/<name>/`: active only for that project, once trusted. The project is
    /// its canonical path.
    case repo(project: String)

    public var project: String? {
        if case .repo(let project) = self { return project }
        return nil
    }
}

/// A mod: its name, unique within its scope.
public struct ModID: Hashable, Sendable, Identifiable {
    public let scope: ModScope
    public let name: String

    public init(scope: ModScope, name: String) {
        self.scope = scope
        self.name = name
    }

    /// One string for the pair, for files and defaults keys that name a mod.
    public var id: String {
        switch scope {
        case .user: return "user/\(name)"
        case .repo(let project): return "repo:\(project)/\(name)"
        }
    }
}
