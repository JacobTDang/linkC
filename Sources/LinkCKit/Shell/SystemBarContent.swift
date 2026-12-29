import Foundation

/// What the system bar says, item by item, and which items a window of a given width shows. Every value is
/// padded to the widest it gets, so nothing moves as the numbers change.
public struct SystemBarContent: Equatable, Sendable {
    public enum Tone: Equatable, Sendable {
        case label, value, warning, error
    }

    public struct Span: Equatable, Sendable {
        public var text: String
        public var tone: Tone

        public init(text: String, tone: Tone) {
            self.text = text
            self.tone = tone
        }
    }

    public struct Item: Equatable, Sendable, Identifiable {
        public enum Kind: String, CaseIterable, Sendable {
            case cpu, gpu, memory, network, api, linkC
        }

        public var id: Kind { kind }
        public var kind: Kind
        public var spans: [Span]
        /// Says in plain words what the item counts.
        public var help: String

        /// The character cells the item takes.
        public var columns: Int { spans.reduce(0) { $0 + $1.text.count } }
    }

    public struct Layout: Equatable, Sendable {
        /// The items from the left edge, in the order shown.
        public var leading: [Item]
        /// linkC's own share, at the right edge.
        public var trailing: Item?
        /// Whether mods' lines have their room, between the two.
        public var showsModLines = false
    }

    /// Cells between two items.
    public static let gap = 3
    private static let blocks: [Character] = ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"]
    private static let gibibyte = 1_073_741_824.0
    private static let longestAPI = "api unreachable".count

    private let cpu: Item
    /// A block for each core's load, after the percent: the first thing a narrower window drops.
    private let coreBlocks: Span
    private let gpu: Item
    private let memory: Item
    private let network: Item
    private let api: Item
    private let linkC: Item

    public init(figures: SystemFigures?, api reach: APIReach, coreCount: Int, memoryTotal: UInt64,
                sessions: [(title: String, load: SessionLoad)] = []) {
        // Before the first pair of readings the values are still coming; after it, a missing one was refused.
        let missing = figures == nil ? "…" : "–"
        let total = Self.gigabytes(figures?.memoryTotal ?? memoryTotal, decimals: 0)
        let coresWidth = "\(coreCount).0".count
        let gigabytesWidth = "\(total).0".count
        let pad = { (text: String?, width: Int) -> String in
            let text = text ?? missing
            return String(repeating: " ", count: max(0, width - text.count)) + text
        }

        let percent = figures?.cpuPercent.map { Int($0.rounded()) }
        let busy: Tone = (percent ?? 0) >= 90 ? .warning : .value
        cpu = Item(kind: .cpu, spans: [
            Span(text: "cpu ", tone: .label),
            Span(text: pad(percent.map { "\($0)%" }, 4) + " ", tone: busy),
            Span(text: pad(figures?.coresInUse.map(Self.tenth), coresWidth) + "/\(coreCount) cores", tone: busy),
        ], help: "How busy this Mac's processor is. Each block is one core. Cores in use adds up how busy each core is")
        let loads = figures?.coreLoads.map { loads in
            String(loads.map { Self.blocks[min(Self.blocks.count - 1, max(0, Int($0 * Double(Self.blocks.count))))] })
        }
        coreBlocks = Span(text: (loads ?? String(repeating: " ", count: coreCount)) + " ", tone: busy)

        let gpuPercent = figures?.gpuPercent
        let gpuTone: Tone = (gpuPercent ?? 0) >= 90 ? .warning : .value
        let gpuMemory = figures?.gpuMemoryUsed.map { Self.gigabytes($0, decimals: 1) + " GB" } ?? missing
        gpu = Item(kind: .gpu, spans: [
            Span(text: "gpu ", tone: .label),
            Span(text: pad(gpuPercent.map { "\($0)%" }, 4), tone: gpuTone),
        ], help: "How busy this Mac's GPU is. GPU memory in use: \(gpuMemory)")

        let pressure: Tone = switch figures?.pressure {
        case .warning: .warning
        case .critical: .error
        case .normal, nil: .value
        }
        let swap = figures?.swapUsed.map { Self.gigabytes($0, decimals: 1) + " GB" } ?? missing
        let level = figures?.pressure.map { "\($0)" } ?? missing
        memory = Item(kind: .memory, spans: [
            Span(text: "mem ", tone: .label),
            Span(text: pad(figures?.memoryUsed.map { Self.gigabytes($0, decimals: 1) }, gigabytesWidth)
                 + "/\(total) GB", tone: pressure),
        ], help: "Memory in use on this Mac, as Activity Monitor counts it. Swap used: \(swap). Memory pressure: \(level)")

        network = Item(kind: .network, spans: [
            Span(text: "net ", tone: .label),
            Span(text: "↓ " + pad(figures?.bytesInPerSecond.map(Self.rate), 8)
                 + " ↑ " + pad(figures?.bytesOutPerSecond.map(Self.rate), 8), tone: .value),
        ], help: "Bytes in and out each second: all traffic on this Mac, not only linkC's")

        let answer: String = switch reach {
        case .checking: "…"
        case .reached(let milliseconds): "\(milliseconds) ms"
        case .unreachable: "unreachable"
        }
        let label = "api "
        // Nothing sits after it on the left, so the room for its longest answer goes behind the answer.
        api = Item(kind: .api, spans: [
            Span(text: label, tone: .label),
            Span(text: answer.padding(toLength: max(answer.count, Self.longestAPI - label.count), withPad: " ",
                                      startingAt: 0), tone: reach == .unreachable ? .error : .value),
        ], help: "Time to open a connection to api.anthropic.com. Nothing is sent on it")

        var share = "linkC and everything it started"
        if let cores = figures?.appCores, let memory = figures?.appMemory {
            share += ". linkC itself: \(Self.tenth(cores)) cores, \(Self.gigabytes(memory, decimals: 1)) GB. "
                + "The rest is the agents, their tool servers and what they run"
        }
        let heaviestFirst = sessions.sorted { ($0.load.memory, $1.title) > ($1.load.memory, $0.title) }
        share += heaviestFirst.map { "\n\($0.title): \($0.load.figures)" }.joined()
        linkC = Item(kind: .linkC, spans: [
            Span(text: "app ", tone: .label),
            Span(text: pad(figures?.linkCCores.map(Self.tenth), coresWidth) + " cores "
                 + pad(figures?.linkCMemory.map { Self.gigabytes($0, decimals: 1) }, gigabytesWidth) + " GB",
                 tone: .value),
        ], help: share)
    }

    /// What a bar `columns` character cells wide shows: whole items only, the most important first, and the
    /// cores' blocks only once every item has its place. Mods' lines, `modColumns` wide together, come right after
    /// the processor and the memory; where those two do not fit beside them, the lines go.
    public func fitting(columns: Int, beside modColumns: Int = 0) -> Layout {
        if modColumns > 0 {
            var layout = fitting(columns: columns - modColumns - Self.gap)
            if layout.leading.contains(where: { $0.kind == .memory }) {
                layout.showsModLines = true
                return layout
            }
        }
        var used = 0
        var kept: [Item.Kind] = []
        for item in [cpu, memory, network, linkC, api, gpu] {
            let next = used + (kept.isEmpty ? 0 : Self.gap) + item.columns
            guard next <= columns else { break }
            used = next
            kept.append(item.kind)
        }
        var cpu = cpu
        if kept.count == Item.Kind.allCases.count, used + coreBlocks.text.count <= columns {
            cpu.spans.insert(coreBlocks, at: 2)
        }
        return Layout(leading: [cpu, gpu, memory, network, api].filter { kept.contains($0.kind) },
                      trailing: kept.contains(.linkC) ? linkC : nil)
    }

    private static func tenth(_ value: Double) -> String {
        String(format: "%.1f", value)
    }

    private static func gigabytes(_ bytes: UInt64, decimals: Int) -> String {
        String(format: "%.*f", decimals, Double(bytes) / gibibyte)
    }

    /// Bytes a second in eight cells: a number of up to three and its unit, in thousands as macOS counts traffic.
    private static func rate(_ bytes: Double) -> String {
        if bytes < 999_500 { return String(format: "%3.0f KB/s", bytes / 1e3) }
        if bytes < 9_950_000 { return String(format: "%.1f MB/s", bytes / 1e6) }
        if bytes < 999_500_000 { return String(format: "%3.0f MB/s", bytes / 1e6) }
        if bytes < 9_950_000_000 { return String(format: "%.1f GB/s", bytes / 1e9) }
        return String(format: "%3.0f GB/s", bytes / 1e9)
    }
}
