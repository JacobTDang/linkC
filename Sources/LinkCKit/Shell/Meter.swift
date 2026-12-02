import Foundation

/// A meter drawn in character cells: `█` for the used part, `░` for the rest.
public enum Meter {
    /// Filled cells of a `cells`-wide meter at `percent`, rounded to the nearest cell. Any use shows at
    /// least one cell, and only a full window fills a meter of more than one cell. A one-cell meter has
    /// no room to tell them apart, so any use fills it.
    public static func filledCells(percent: Int, cells: Int) -> Int {
        guard cells > 0 else { return 0 }
        let clamped = min(max(percent, 0), 100)
        if clamped == 0 { return 0 }
        if clamped == 100 || cells == 1 { return cells }
        let filled = Int((Double(clamped) * Double(cells) / 100).rounded())
        return min(max(filled, 1), cells - 1)
    }

    /// The meter's two runs of text.
    public static func bar(percent: Int, cells: Int) -> (filled: String, track: String) {
        let filled = filledCells(percent: percent, cells: cells)
        return (String(repeating: "█", count: filled), String(repeating: "░", count: max(cells, 0) - filled))
    }
}
