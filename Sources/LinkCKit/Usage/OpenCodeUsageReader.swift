import Foundation

/// Counts the requests OpenCode sent today, from `opencode stats --days 1 --json` (verified against
/// OpenCode 2.x; `--days 1` is today from local midnight). OpenCode's free models publish no quota, so
/// there is no limit to measure the count against: the reading carries the count and nothing else.
///
/// The count is `steps`: one step is one model request, and a prompt that calls tools sends several.
/// `prompts` counts only what the user typed.
public struct OpenCodeUsageReader: Sendable {
    private let executable: String?
    private let run: UsageCommandRunner

    /// `executable` is the `opencode` linkC launches, nil when none is installed.
    public init(executable: String?, run: @escaping UsageCommandRunner = UsageCommand.live) {
        self.executable = executable
        self.run = run
    }

    /// Runs `opencode stats`, off the main actor: it waits for the process.
    public func read(now: Date = Date()) -> AgentUsage {
        UsageCommand.read(
            agent: .opencode, command: "opencode stats", executable: executable,
            arguments: ["stats", "--days", "1", "--json"],
            // The same environment linkC launches OpenCode with: a poll must not start its self-update.
            environment: AgentDescriptor.environment(for: .opencode, home: FileManager.default.homeDirectoryForCurrentUser),
            run: run
        ) { try Self.parse($0, now: now) }
    }

    private struct Stats: Decodable {
        let steps: Int?
    }

    static func parse(_ data: Data, now: Date) throws -> AgentUsage {
        let stats: Stats
        do {
            stats = try JSONDecoder().decode(Stats.self, from: data)
        } catch {
            throw LinkCError.parse("opencode stats is not the JSON linkC expects (\(error.localizedDescription))")
        }
        guard let steps = stats.steps else { throw LinkCError.parse("opencode stats has no steps count") }
        guard steps >= 0 else { throw LinkCError.parse("opencode stats has a steps count of \(steps)") }
        return AgentUsage(
            agent: .opencode,
            windows: [UsageWindow(label: "today", usedPercent: nil, tokens: nil, resetsAt: nil, requests: steps)],
            planType: "OpenCode publishes no quota", observedAt: now, unavailableReason: nil)
    }
}
