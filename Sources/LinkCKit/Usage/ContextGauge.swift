import Foundation

/// The small context bar in a split pane's title row: how full the session's context window is, as its
/// agent reports it. Pure.
public struct ContextGauge: Equatable, Sendable {
    /// 0–1, the share of the bar filled.
    public let fill: Double
    /// The percent as text, such as "38%".
    public let text: String
    /// Amber past 75%, red from 90%; nil below, drawn in the plain text colour.
    public let tone: TUITone?

    /// nil when the agent has reported no percent. A percent outside 0–100 is held to the bar's ends.
    public init?(percent: Int?) {
        guard let percent else { return nil }
        let held = min(max(percent, 0), 100)
        fill = Double(held) / 100
        text = "\(held)%"
        tone = held >= 90 ? .error : held > 75 ? .working : nil
    }
}
