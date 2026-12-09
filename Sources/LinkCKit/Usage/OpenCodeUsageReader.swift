import Foundation

/// Counts the requests OpenCode sent today, from `opencode stats --days 1 --json` (verified against
/// OpenCode 2.x; `--days 1` is today from local midnight). OpenCode's free models publish no quota, so
/// there is no limit to measure the count against: the reading carries the count and the local midnight that
/// ends its day (`resetsAt`), so a count is not shown past the day it counts.
///
/// The count is `steps`: one step is one model request, and a prompt that calls tools sends several.
/// `prompts` counts only what the user typed.
public struct OpenCodeUsageReader: Sendable {
    /// The day's requests the meter measures against. OpenCode's free models publish no cap; the owner chose
    /// to read them against 1000 a day, the same as OpenRouter's free tier.
    public static let assumedDailyRequests = 1000

    private let executable: String?
    private let run: UsageCommandRunner

    /// `executable` is the `opencode` linkC launches, nil when none is installed.
    public init(executable: String?, run: @escaping UsageCommandRunner = UsageCommand.live) {
        self.executable = executable
        self.run = run
    }

    /// Runs `opencode stats`, off the main actor: it waits for the process. `calendar` says where midnight falls.
    public func read(now: Date = Date(), calendar: Calendar = .current) -> AgentUsage {
        UsageCommand.read(
            agent: .opencode, command: "opencode stats", executable: executable,
            // Without `--standalone`, so the call goes through OpenCode's background service: `--standalone` would
            // start a private server of its own on every poll.
            arguments: ["stats", "--days", "1", "--json"],
            // The same environment linkC launches OpenCode with: a poll must not start its self-update.
            environment: AgentDescriptor.environment(for: .opencode, home: FileManager.default.homeDirectoryForCurrentUser),
            run: run
        ) { try Self.parse($0, now: now, calendar: calendar) }
    }

    private struct Stats: Decodable {
        let steps: Int?
    }

    static func parse(_ data: Data, now: Date, calendar: Calendar) throws -> AgentUsage {
        let stats: Stats
        do {
            stats = try JSONDecoder().decode(Stats.self, from: data)
        } catch {
            throw LinkCError.parse("opencode stats is not the JSON linkC expects (\(error.localizedDescription))")
        }
        guard let steps = stats.steps else { throw LinkCError.parse("opencode stats has no steps count") }
        guard steps >= 0 else { throw LinkCError.parse("opencode stats has a steps count of \(steps)") }
        // The next local midnight after `now`, never `now` itself. `nextDate` follows the calendar through a day
        // that is 23 or 25 hours long.
        guard let midnight = calendar.nextDate(
            after: now, matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime
        ) else { throw LinkCError.parse("the next local midnight after \(now) could not be worked out") }
        return AgentUsage(
            agent: .opencode,
            windows: [UsageWindow(label: "day", usedPercent: Double(steps) / Double(Self.assumedDailyRequests) * 100,
                                  tokens: nil, resetsAt: midnight, requests: steps,
                                  requestLimit: Self.assumedDailyRequests)],
            planType: "\(Self.assumedDailyRequests) requests/day, assumed: OpenCode publishes no quota",
            observedAt: now, unavailableReason: nil)
    }
}
