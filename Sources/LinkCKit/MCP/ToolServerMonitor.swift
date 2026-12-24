import Foundation
import Observation

/// Settings > Servers: the user's tool servers, the copies of each that run in linkC's Claude sessions, and closing them.
/// It reads only when told to, which the page does while it is on screen.
@MainActor
@Observable
public final class ToolServerMonitor {
    /// Where the readings come from and what stops a copy. None of it runs on the main thread.
    struct Source: Sendable {
        var servers: @Sendable () async throws -> [UserToolServer]
        /// The copies, and how many Claude sessions were looked at.
        var copies: @Sendable () async throws -> ([ToolServerCopy], sessions: Int)
        /// How many calls to these copies are in progress; nil when a session has no transcript to tell from.
        var openCalls: @Sendable ([ToolServerCopy]) async throws -> Int?
        /// Stops the copies and returns how many ended.
        var stop: @Sendable ([ToolServerCopy]) async -> Int
    }

    /// What came of the last press of a row's close.
    public enum Outcome: Equatable, Sendable {
        case closed(Int)
        /// Closing now would break something; the user decides.
        case asks(String)
        case failed(String)
    }

    public private(set) var servers: [UserToolServer] = []
    /// Why the list or the copies could not be read.
    public private(set) var problem: String?
    public private(set) var outcome: [String: Outcome] = [:]
    /// The servers being closed now.
    public private(set) var closing: Set<String> = []

    private var copies: [String: [ToolServerCopy]] = [:]
    private var sessions = 0
    private let source: Source

    init(source: Source) {
        self.source = source
    }

    public func refresh() async {
        do {
            let servers = try await source.servers()
            let (copies, sessions) = try await source.copies()
            self.servers = servers
            self.copies = Dictionary(grouping: copies, by: \.name)
            self.sessions = sessions
            problem = nil
            outcome = outcome.filter { name, outcome in
                if case .closed = outcome { return !canClose(name) }
                return true
            }
        } catch {
            problem = "linkC cannot read your tool servers: \(error.localizedDescription)"
        }
    }

    private func running(_ name: String) -> [ToolServerCopy] { copies[name, default: []].filter(\.isRunning) }

    public func canClose(_ name: String) -> Bool { !running(name).isEmpty }

    /// Closes every running copy of `name`. With a call in progress it asks first, and `confirmed` is the answer.
    public func close(_ name: String, confirmed: Bool = false) async {
        guard closing.insert(name).inserted else { return }
        defer { closing.remove(name) }
        outcome[name] = nil
        await refresh()
        let running = running(name)
        guard problem == nil, !running.isEmpty else { return }
        if !confirmed {
            do {
                switch try await source.openCalls(running) {
                case nil: return outcome[name] = .asks("linkC cannot tell if a call is in progress.")
                case 0?: break
                case 1?: return outcome[name] = .asks("A call in progress will fail.")
                case let calls?: return outcome[name] = .asks("\(calls) calls in progress will fail.")
                }
            } catch {
                return outcome[name] = .asks("linkC cannot tell if a call is in progress: \(error.localizedDescription)")
            }
        }
        let stopped = await source.stop(running)
        outcome[name] = stopped == running.count
            ? .closed(stopped) : .failed("\(running.count - stopped) of \(running.count) copies did not stop.")
        await refresh()
    }

    /// The user does not close it after all.
    public func keep(_ name: String) { outcome[name] = nil }

    // MARK: - Words

    /// The line under a server's name.
    public func detail(of server: UserToolServer, isOn: Bool) -> String {
        (isOn ? "" : "Off for sessions opened or restarted from now on. ") + state(of: server)
    }

    private func state(of server: UserToolServer) -> String {
        guard server.inClaude else { return "Codex only: its copies are not counted or closed here." }
        guard !server.isRemote else { return "Remote: nothing runs on this Mac." }
        let running = running(server.name)
        let waiting = copies[server.name, default: []].count - running.count
        var words: [String] = []
        if !running.isEmpty {
            words.append("\(running.count) running, \(Self.size(running.reduce(0) { $0 + $1.memory })).")
        } else if waiting == 0, sessions > 0 {
            // Some servers turn into another program as they start.
            words.append("No running copy recognised.")
        } else {
            words.append("None running.")
        }
        if waiting > 0 { words.append("\(waiting) waiting for a call.") }
        let standIns = running.count(where: \.isStandIn), direct = running.count - standIns
        if standIns > 0, direct > 0 {
            words.append("Closed: \(standIns) start\(standIns == 1 ? "s" : "") again at \(standIns == 1 ? "its" : "their") next call, "
                         + "\(direct) stay\(direct == 1 ? "s" : "") disconnected until /mcp > Reconnect in "
                         + "\(direct == 1 ? "its session" : "their sessions").")
        } else if standIns > 0 {
            words.append("A closed copy starts again at its next call.")
        } else if direct > 0 {
            words.append("A closed copy stays disconnected until /mcp > Reconnect in its session.")
        }
        return words.joined(separator: " ")
    }

    private static func size(_ bytes: UInt64) -> String {
        let megabytes = Double(bytes) / 1_048_576
        return megabytes < 1024 ? "\(Int(megabytes.rounded())) MB" : String(format: "%.1f GB", megabytes / 1024)
    }
}
