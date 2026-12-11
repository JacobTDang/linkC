import Foundation

/// A resize drag in progress on a split: the layout it started from, and the layout it has made.
/// Each step applies the drag's whole translation to `start`, so the divider stays under the pointer.
/// Pure value type.
public struct SplitDrag: Equatable, Sendable {
    public let start: SplitTree
    public let current: SplitTree

    /// The step of `drag` over a split that shows `shown`: `resize` applied to where the drag started.
    /// With no drag, or one that started on a layout of another shape (its divider went away mid-drag
    /// and the drag never ended), the drag starts over from `shown`.
    public static func step(_ drag: SplitDrag?, over shown: SplitTree,
                            _ resize: (SplitTree) -> SplitTree) -> SplitDrag {
        let start = drag.map(\.start).flatMap { $0.hasSameShape(as: shown) ? $0 : nil } ?? shown
        return SplitDrag(start: start, current: resize(start))
    }

    /// The layout to show over a split showing `shown`: the drag's when it has the same shape, else nil.
    public func tree(over shown: SplitTree) -> SplitTree? {
        current.hasSameShape(as: shown) ? current : nil
    }
}
