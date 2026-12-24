import Foundation

/// What a project's header says on its right.
public enum ProjectHeaderTrailing: Equatable, Sendable {
    case none
    /// A coral `◉ n`: n of the rows it hides want you.
    case wantsYou(Int)
    /// A dim `n`: the rows the project hides while it is collapsed.
    case hidden(Int)

    /// Only a collapsed project says anything, as an open one's rows speak for themselves: how many of the rows it
    /// hides want you, else how many it hides.
    public static func of(wantsYou: Int, rowCount: Int, isExpanded: Bool) -> ProjectHeaderTrailing {
        if isExpanded { return .none }
        if wantsYou > 0 { return .wantsYou(wantsYou) }
        return rowCount > 0 ? .hidden(rowCount) : .none
    }
}
