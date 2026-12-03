import Foundation

/// What a project's header says on its right.
public enum ProjectHeaderTrailing: Equatable, Sendable {
    case none
    /// A coral `◉ n`: n of its sessions want you.
    case wantsYou(Int)
    /// A dim `n`: the rows the project hides while it is collapsed.
    case hidden(Int)

    /// The sessions that want you win, open or collapsed; else the count of rows a collapsed project hides.
    public static func of(wantsYou: Int, rowCount: Int, isExpanded: Bool) -> ProjectHeaderTrailing {
        if wantsYou > 0 { return .wantsYou(wantsYou) }
        if !isExpanded, rowCount > 0 { return .hidden(rowCount) }
        return .none
    }
}
