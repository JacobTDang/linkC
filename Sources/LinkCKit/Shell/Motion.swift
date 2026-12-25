import Foundation

/// linkC's motion: one set of short, quiet moves that show where a change came from. What is new is in place, at its
/// size and with the keyboard, from the first frame; only how it is drawn moves. What it replaces goes at once.
public enum Motion {
    /// What takes the place of something else: a terminal, a tab, a screen.
    public static let enter: TimeInterval = 0.14
    /// Rows that open or fold, and the rows below that make room.
    public static let fold: TimeInterval = 0.16
    /// A split's row on its way to a pane, which can be a window's width away.
    public static let slide: TimeInterval = 0.2
    /// How long what stands out while something moves stays so afterwards.
    public static let linger: TimeInterval = 0.7

    /// How something is drawn as it starts to enter.
    public struct Entrance: Equatable, Sendable {
        public let opacity: Double
        /// Points to the right of its place; to the left when negative.
        public let offset: Double

        public static let rest = Entrance(opacity: 1, offset: 0)
    }

    /// Back enters from the left and forward from the right; anything else only fades in, and so does everything
    /// with Reduce Motion. It starts dim, not invisible, so no frame is blank.
    public static func entrance(_ move: NavigationMove?, reduceMotion: Bool) -> Entrance {
        let slide = 10.0
        let offset = switch move {
        case _ where reduceMotion: 0.0
        case .back?: -slide
        case .forward?: slide
        case nil: 0.0
        }
        return Entrance(opacity: 0.3, offset: offset)
    }

    /// Whether a switch at `now` enters with motion, given the one before it. Keys pressed quickly pass many
    /// terminals: each then shows at once, or the center would stay dim for as long as they are pressed.
    public static func plays(at now: TimeInterval, last: TimeInterval?) -> Bool {
        guard let last else { return true }
        return now - last > 0.25
    }
}
