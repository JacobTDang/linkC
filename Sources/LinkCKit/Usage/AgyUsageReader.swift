import Foundation

/// Reads agy's quota from `agy usage --json`, which costs no model tokens (verified against agy 1.5.26).
/// Its answer holds the quota in `command.data.groups[].buckets[]`: a bucket per window (`weekly`, `5h`),
/// with the fraction of it still left and when it refills. linkC never reads agy's own files or tokens.
/// When agy reports more than one group, each window is kept with its group (`UsageWindow.group`), since every
/// group has a window of each kind.
public struct AgyUsageReader: Sendable {
    private let executable: String?
    private let run: UsageCommandRunner

    /// `executable` is the `agy` linkC launches, nil when none is installed.
    public init(executable: String?, run: @escaping UsageCommandRunner = UsageCommand.live) {
        self.executable = executable
        self.run = run
    }

    /// Runs `agy usage --json`, off the main actor: it waits for the process.
    public func read(now: Date = Date()) -> AgentUsage {
        UsageCommand.read(
            agent: .agy, command: "agy usage", executable: executable, arguments: ["usage", "--json"], run: run
        ) { try Self.parse($0, now: now) }
    }

    private struct Output: Decodable {
        struct Command: Decodable {
            struct Payload: Decodable {
                struct Group: Decodable {
                    struct Bucket: Decodable {
                        let id: String?
                        let window: String?
                        let remainingFraction: Double?
                        let resetTime: String?
                    }
                    let name: String?
                    let buckets: [Bucket]?
                }
                let groups: [Group]?
            }
            let data: Payload?
        }
        let command: Command?
    }

    static func parse(_ data: Data, now: Date) throws -> AgentUsage {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let output: Output
        do {
            output = try decoder.decode(Output.self, from: data)
        } catch {
            throw LinkCError.parse("agy usage is not the JSON linkC expects (\(error.localizedDescription))")
        }
        // A group with no buckets has no window to tell apart from another's.
        let groups = (output.command?.data?.groups ?? []).filter { !($0.buckets ?? []).isEmpty }
        guard !groups.isEmpty else { throw LinkCError.parse("agy usage lists no quota buckets") }
        let tagsWindows = groups.count > 1
        var names: [String] = []
        var windows: [UsageWindow] = []
        for (index, group) in groups.enumerated() {
            let name = group.name.flatMap { $0.isEmpty ? nil : $0 }
            if let name { names.append(name) }
            if tagsWindows, name == nil {
                throw LinkCError.parse("agy usage has several groups and group \(index + 1) has no name")
            }
            for bucket in group.buckets ?? [] {
                windows.append(try window(of: bucket, group: tagsWindows ? name : nil))
            }
        }
        return AgentUsage(agent: .agy, windows: windows, planType: names.isEmpty ? nil : names.joined(separator: ", "),
                          observedAt: now, unavailableReason: nil)
    }

    private static func window(of bucket: Output.Command.Payload.Group.Bucket, group: String?) throws -> UsageWindow {
        let id = bucket.id ?? "without an id"
        guard let window = bucket.window else { throw LinkCError.parse("agy usage bucket \(id) has no window") }
        guard let remaining = bucket.remainingFraction else {
            throw LinkCError.parse("agy usage bucket \(id) has no remaining_fraction")
        }
        guard (0...1).contains(remaining) else {
            throw LinkCError.parse("agy usage bucket \(id) has a remaining_fraction of \(remaining), not from 0 to 1")
        }
        var resetsAt: Date?
        if let text = bucket.resetTime {
            guard let date = Self.date(text) else {
                throw LinkCError.parse("agy usage bucket \(id) has a reset_time that is not a date: \(text)")
            }
            resetsAt = date
        }
        return UsageWindow(label: window == "weekly" ? "7d" : window, usedPercent: (1 - remaining) * 100,
                           tokens: nil, resetsAt: resetsAt, group: group)
    }

    private static func date(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text)
    }
}
