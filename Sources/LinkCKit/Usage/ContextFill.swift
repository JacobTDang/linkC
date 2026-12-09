import Foundation

/// How full a session's context is, 0–1, for the inspector's context meter.
public enum ContextFill {
    /// Claude's own figure (`context_window.used_percentage` from its status line) when it sent one: it knows
    /// the model's real window. Otherwise linkC's estimate from the transcript, which assumes a window by the
    /// model's name and so is wrong for any model whose window it does not know.
    public static func resolve(reportedPercent: Int?, estimated: Double?) -> Double? {
        if let reportedPercent { return Double(reportedPercent) / 100 }
        return estimated
    }
}
