import Foundation

/// The cores and memory one session takes: its agent and everything started from it, tool servers and builds included.
public struct SessionLoad: Equatable, Sendable {
    /// A program in it, all its processes together.
    private struct Share {
        var name: String
        var count = 0
        var cores = 0.0
        var memory: UInt64 = 0
    }

    /// The cores from which a program is named beside the figures: it is at work, not waiting.
    private static let busy = 0.5
    private static let mostListed = 8

    public let cores: Double
    public let memory: UInt64
    /// "2.4 cores 1.3 GB", after the name of the program that takes the most cores while one is busy.
    public let words: String
    /// The same in full, with what each program in it takes.
    public let help: String

    /// "2.4 cores, 1.3 GB".
    var figures: String { Self.figures(cores, memory, separator: ", ") }

    init(own: SystemFigures.Program, below: [SystemFigures.Program]) {
        cores = below.reduce(own.cores) { $0 + $1.cores }
        memory = below.reduce(own.memory) { $0 + $1.memory }
        var shares: [String: Share] = [:]
        for program in below {
            shares[program.name, default: Share(name: program.name)].count += 1
            shares[program.name]?.cores += program.cores
            shares[program.name]?.memory += program.memory
        }
        let busiest = shares.values.max { ($0.cores, $1.name) < ($1.cores, $0.name) }
        let name = busiest.flatMap { $0.cores >= Self.busy ? $0.name + "  " : nil } ?? ""
        words = name + Self.figures(cores, memory, separator: " ")

        let listed = shares.values.sorted { ($0.memory, $1.name) > ($1.memory, $0.name) }
        var lines = ["This session and everything it started: " + Self.figures(cores, memory, separator: ", "),
                     "itself: " + Self.figures(own.cores, own.memory, separator: ", ")]
        lines += listed.prefix(Self.mostListed).map { share in
            share.name + (share.count > 1 ? " ×\(share.count)" : "") + ": " + Self.figures(share.cores, share.memory, separator: ", ")
        }
        if listed.count > Self.mostListed { lines.append("and \(listed.count - Self.mostListed) more") }
        help = lines.joined(separator: "\n")
    }

    /// Each session's load, by its id. `roots` are the processes the sessions run in; one that is gone has none.
    static func all(roots: [String: pid_t], in programs: [pid_t: SystemFigures.Program]) -> [String: SessionLoad] {
        let children = Dictionary(grouping: programs.keys) { programs[$0]?.parent ?? 0 }
        return roots.compactMapValues { root in
            guard let own = programs[root] else { return nil }
            var below: [pid_t] = children[root] ?? []
            var next = 0
            while next < below.count {
                below += children[below[next]] ?? []
                next += 1
            }
            return SessionLoad(own: own, below: below.compactMap { programs[$0] })
        }
    }

    private static func figures(_ cores: Double, _ memory: UInt64, separator: String) -> String {
        let megabytes = Double(memory) / 1_048_576
        return String(format: "%.1f cores", cores) + separator
            + (megabytes < 999.5 ? String(format: "%.0f MB", megabytes) : String(format: "%.1f GB", megabytes / 1024))
    }
}
