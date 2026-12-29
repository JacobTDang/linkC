import Foundation

/// When linkC's web pages need a new graphics process. macOS writes a report for each time a program freezes the
/// graphics chip, and after two it refuses everything more that WebKit's graphics process draws: every web page is then
/// one flat colour until that process is a new one. WebKit is not told, so linkC goes by the reports.
public struct GraphicsFreezes {
    /// Where macOS puts the reports. Administrators can read it.
    public static let reports = URL(fileURLWithPath: "/Library/Logs/DiagnosticReports", isDirectory: true)
    /// Freezes come in twos, and one is written as two files: the restart waits until they are over.
    static let settle: TimeInterval = 1
    /// A page that freezes the chip each time it draws does not restart the process without a pause.
    static let interval: TimeInterval = 30

    private var seen: Set<String>
    private var isWaiting = false
    private var last: TimeInterval?

    /// `existing` is what the folder holds now: freezes that are over.
    public init(existing: [String]) { seen = Set(existing) }

    /// How long to wait before the restart a new report asks for. Nil when `names`, the folder's files now, hold no new
    /// one from WebKit, or a restart waits already.
    public mutating func restartDelay(listing names: [String], at now: TimeInterval) -> TimeInterval? {
        let new = names.filter { !seen.contains($0) }
        seen = Set(names)
        guard !isWaiting, new.contains(where: { $0.hasPrefix("gpuEvent-com.apple.WebKit-") }) else { return nil }
        isWaiting = true
        guard let last else { return Self.settle }
        return max(Self.settle, last + Self.interval - now)
    }

    public mutating func restarted(at now: TimeInterval) {
        isWaiting = false
        last = now
    }
}
