import Foundation

/// How a usage reader starts an agent's CLI: `executable`, its arguments, extra environment and a time
/// limit. Injected, so a test never runs one.
public typealias UsageCommandRunner = @Sendable (
    _ executable: String, _ arguments: [String], _ environment: [String: String], _ timeout: TimeInterval
) throws -> ProcessResult

/// Reads an agent's usage from its own CLI: runs it once, and turns everything that can go wrong into a
/// failed reading that says why. Shared by the readers that ask a CLI (agy, OpenCode).
public enum UsageCommand {
    /// A usage command costs no model tokens and answers at once; a stalled one is a failed read.
    static let timeout: TimeInterval = 10

    /// The longest reason shown: a CLI's stderr can run to pages, and the reason goes in a hover.
    private static let reasonLimit = 300

    public static let live: UsageCommandRunner = { executable, arguments, environment, timeout in
        try LiveProcessRunner.runCapturingSync(
            executable: executable, args: arguments, cwd: nil, env: environment, timeout: timeout,
            inheritsStdin: false)
    }

    /// The reading `parse` makes of what `command` printed. A CLI that is not installed (`executable`
    /// nil) has nothing to report, which is not a failure; one that fails, stalls, or prints what `parse`
    /// rejects is a failed read, with the reason.
    static func read(
        agent: AgentKind, command: String, executable: String?, arguments: [String],
        environment: [String: String] = [:], run: UsageCommandRunner, parse: (Data) throws -> AgentUsage
    ) -> AgentUsage {
        guard let executable else { return .unavailable(agent, reason: "\(agent.rawValue) is not installed") }
        let result: ProcessResult
        do {
            result = try run(executable, arguments, environment, timeout)
        } catch ProcessRunnerError.timedOut(let seconds) {
            return .unavailable(agent, reason: "\(command) did not answer within \(seconds) s", failed: true)
        } catch {
            return .unavailable(agent, reason: "\(command) could not be run: \(error.localizedDescription)", failed: true)
        }
        guard result.status == 0 else {
            let words = LiveProcessRunner.meaningfulStderr(Data(result.stderr.utf8))
            let reason = words.isEmpty ? "\(command) exited \(result.status)"
                : "\(command) exited \(result.status): \(capped(words))"
            return .unavailable(agent, reason: reason, failed: true)
        }
        do {
            return try parse(Data(result.stdout.utf8))
        } catch {
            return .unavailable(agent, reason: error.localizedDescription, failed: true)
        }
    }

    private static func capped(_ words: String) -> String {
        words.count > reasonLimit ? String(words.prefix(reasonLimit)) + "…" : words
    }
}
