import Foundation

/// A resize drag in progress on a split: the split it started from, and the one it has made.
/// Each step applies the drag's whole translation to `start`, so the divider stays under the pointer.
/// Pure value type.
public struct SplitDrag: Equatable, Sendable {
    public let start: SizedSplit
    public let current: SizedSplit

    /// The step of `drag` over a split that shows `shown`: `resize` applied to where the drag started.
    /// With no drag, or one that started on a layout of another shape (its divider went away mid-drag
    /// and the drag never ended), the drag starts over from `shown`.
    public static func step(_ drag: SplitDrag?, over shown: SizedSplit,
                            _ resize: (SizedSplit) -> SizedSplit) -> SplitDrag {
        let start = drag.map(\.start).flatMap { $0.tree.hasSameShape(as: shown.tree) ? $0 : nil } ?? shown
        return SplitDrag(start: start, current: resize(start))
    }

    /// What to show over a split showing `shown`: what the drag made when it has the same shape, else nil.
    public func split(over shown: SizedSplit) -> SizedSplit? {
        current.tree.hasSameShape(as: shown.tree) ? current : nil
    }
}
