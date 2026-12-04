import Foundation

/// The attention block pinned above the left column's scroll: every session that wants you, in a box. It
/// shows nothing at all while nothing does. Pure: the view draws what this says.
public struct AttentionBlock: Equatable, Sendable {
    /// The rows the block shows at once; more scroll inside it.
    public static let maxVisibleRows = 4

    /// How long the block, and a row in it, takes to slide in or out, in seconds.
    public static let slideDuration: Double = 0.28

    /// How the block or a row comes and goes: sliding in from the right edge, or, with Reduce Motion on,
    /// only fading.
    public enum Entrance: Equatable, Sendable {
        case slide
        case fade
    }

    public let items: [AttentionItem]

    public init(items: [AttentionItem]) {
        self.items = items
    }

    /// Whether the block is on screen: only while something wants you.
    public var isShown: Bool { !items.isEmpty }

    /// The header's qualifier, on its right: how many sessions want you.
    public var qualifier: String { String(items.count) }

    /// The rows in view at once: all of them up to `maxVisibleRows`.
    public var visibleRowCount: Int { min(items.count, Self.maxVisibleRows) }

    /// Whether some rows sit out of view and the block scrolls.
    public var scrolls: Bool { items.count > Self.maxVisibleRows }

    public static func entrance(reduceMotion: Bool) -> Entrance {
        reduceMotion ? .fade : .slide
    }
}
