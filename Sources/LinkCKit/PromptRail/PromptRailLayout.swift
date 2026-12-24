import Foundation

/// Where the rail's ticks stand: `spacing` apart or a little more, one for each message while there is room, then one
/// for several. The rail stays short, so that it reads as a rail and not as a wall of dashes.
public struct PromptRailLayout: Equatable, Sendable {
    public static let spacing: CGFloat = 12
    private static let longest: CGFloat = 320

    public let count: Int
    /// From the first tick to the last.
    public let height: CGFloat
    public let ticks: Int

    public init(count: Int, room: CGFloat) {
        self.count = count
        height = min(CGFloat(max(0, count - 1)) * Self.spacing, max(0, min(room, Self.longest)))
        ticks = min(count, max(min(count, 2), Int(height / Self.spacing) + 1))
    }

    /// The tick that stands for message `index`.
    public func tick(of index: Int) -> Int {
        guard ticks < count, count > 1 else { return index }
        return Int((Double(index) / Double(count - 1) * Double(ticks - 1)).rounded())
    }

    /// Where tick `tick` is, from the first.
    public func offset(ofTick tick: Int) -> CGFloat {
        ticks > 1 ? height * CGFloat(tick) / CGFloat(ticks - 1) : 0
    }

    /// The message nearest `y`, measured from the first tick.
    public func item(at y: CGFloat) -> Int {
        guard height > 0 else { return 0 }
        return max(0, min(count - 1, Int((y / height * CGFloat(count - 1)).rounded())))
    }
}
