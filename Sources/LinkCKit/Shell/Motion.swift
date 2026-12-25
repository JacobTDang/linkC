import Foundation

/// linkC's motion: one set of short, quiet moves that show where a change came from. What is new is in place, at its
/// size and with the keyboard, from the first frame; only how it is drawn moves. What it replaces goes at once.
public enum Motion {
    /// What appears beside or over something: a row, a mark, a bar that stands out. Also how fast what arrives
    /// brightens.
    public static let enter: TimeInterval = 0.14
    /// What takes the place of something else: a terminal, a tab, a screen.
    public static let arrive: TimeInterval = 0.24
    /// Rows that open or fold, and the rows below that make room.
    public static let fold: TimeInterval = 0.16
    /// A split's row on its way to a pane, which can be a window's width away.
    public static let slide: TimeInterval = 0.2
    /// How long what stands out while something moves stays so afterwards.
    public static let linger: TimeInterval = 0.7

    /// The ways a place comes in. Each move takes another at random (`NavigationHistory`).
    public enum Style: CaseIterable, Sendable {
        /// From the side the move came from.
        case slide
        /// From just below, and from just above.
        case rise, drop
        /// Grows into its place from a little smaller; `pop` from smaller still, and a touch past it before it settles.
        case zoom, pop
        /// Opens out from the side the move came from.
        case unfold
    }

    /// How something is drawn as it starts to enter.
    public struct Entrance: Equatable, Sendable {
        public let opacity: Double
        /// Points to the right of its place; to the left when negative.
        public var x = 0.0
        /// Points below its place; above when negative.
        public var y = 0.0
        public var scaleX = 1.0
        public var scaleY = 1.0
        /// The point across its width that scaling keeps where it is: 0 is its left edge, 1 its right.
        public var pivot = 0.5
        /// How it moves into place: the control points of its curve.
        public var curve = Curve.glide

        public static let rest = Entrance(opacity: 1)
    }

    /// A timing curve's control points.
    public struct Curve: Equatable, Sendable {
        public let x1, y1, x2, y2: Double

        /// Off at once and to a gentle stop.
        public static let glide = Curve(x1: 0.16, y1: 1, x2: 0.3, y2: 1)
        /// Past its end by a little, then back.
        public static let spring = Curve(x1: 0.3, y1: 1.45, x2: 0.5, y2: 1)
    }

    /// Back enters from the left and forward from the right. The first thing opened only fades in, and so does
    /// everything with Reduce Motion. It starts dim, not invisible, so no frame is blank.
    public static func entrance(_ move: NavigationMove?, style: Style, reduceMotion: Bool) -> Entrance {
        let dim = 0.3
        guard let move, !reduceMotion else { return Entrance(opacity: dim) }
        switch style {
        case .slide: return Entrance(opacity: dim, x: move == .back ? -36 : 36)
        case .rise: return Entrance(opacity: dim, y: 28)
        case .drop: return Entrance(opacity: dim, y: -28)
        case .zoom: return Entrance(opacity: dim, scaleX: 0.96, scaleY: 0.96)
        case .pop: return Entrance(opacity: dim, scaleX: 0.92, scaleY: 0.92, curve: .spring)
        case .unfold: return Entrance(opacity: dim, scaleX: 0.88, pivot: move == .back ? 0 : 1)
        }
    }

    /// Whether a switch at `now` enters with motion, given the one before it. Keys pressed quickly pass many
    /// terminals: each then shows at once, or the center would stay dim for as long as they are pressed.
    public static func plays(at now: TimeInterval, last: TimeInterval?) -> Bool {
        guard let last else { return true }
        return now - last > 0.25
    }
}
