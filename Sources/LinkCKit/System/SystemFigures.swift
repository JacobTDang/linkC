import Foundation

/// What two samples say: the rates between them, and the later one's memory. Nil where a reading was refused.
public struct SystemFigures: Equatable, Sendable {
    /// The fastest an interface's counter can honestly grow: 10 Gbit/s. More than that is a counter that was reset.
    private static let fastestBytesPerSecond = 1.25e9

    /// One process between the two samples.
    public struct Program: Equatable, Sendable {
        public var name: String
        public var parent: pid_t
        /// The cores it kept busy.
        public var cores: Double
        public var memory: UInt64
    }

    /// Each core's busy share, 0 to 1.
    public var coreLoads: [Double]?
    public var memoryUsed: UInt64?
    public var memoryTotal: UInt64?
    public var swapUsed: UInt64?
    public var pressure: MemoryPressure?
    public var bytesInPerSecond: Double?
    public var bytesOutPerSecond: Double?
    /// The cores linkC's process tree kept busy.
    public var linkCCores: Double?
    public var linkCMemory: UInt64?
    /// The part of both that is linkC itself and not what runs in it.
    public var appCores: Double?
    public var appMemory: UInt64?
    /// linkC and every process under it. Nil until two samples have them.
    public var programs: [pid_t: Program]?
    public var gpuPercent: Int?
    public var gpuMemoryUsed: UInt64?

    /// The cores' busy shares added up: two half-busy cores are one in use.
    public var coresInUse: Double? { coreLoads.map { $0.reduce(0, +) } }

    public var cpuPercent: Double? {
        coreLoads.flatMap { $0.isEmpty ? nil : $0.reduce(0, +) / Double($0.count) * 100 }
    }

    public init(coreLoads: [Double]?, memoryUsed: UInt64?, memoryTotal: UInt64?, swapUsed: UInt64?,
                pressure: MemoryPressure?, bytesInPerSecond: Double?, bytesOutPerSecond: Double?, linkCCores: Double?,
                linkCMemory: UInt64?, appCores: Double? = nil, appMemory: UInt64? = nil,
                gpuPercent: Int? = nil, gpuMemoryUsed: UInt64? = nil) {
        self.coreLoads = coreLoads
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.swapUsed = swapUsed
        self.pressure = pressure
        self.bytesInPerSecond = bytesInPerSecond
        self.bytesOutPerSecond = bytesOutPerSecond
        self.linkCCores = linkCCores
        self.linkCMemory = linkCMemory
        self.appCores = appCores
        self.appMemory = appMemory
        self.gpuPercent = gpuPercent
        self.gpuMemoryUsed = gpuMemoryUsed
    }

    public init(from previous: SystemSample, to current: SystemSample) {
        let seconds = current.time - previous.time
        let network = Self.rates(previous.interfaces, current.interfaces, over: seconds)
        let cores = Self.cores(previous, current)
        self.init(
            coreLoads: Self.loads(previous.cores, current.cores),
            memoryUsed: current.memoryUsed, memoryTotal: current.memoryTotal, swapUsed: current.swapUsed,
            pressure: current.pressure, bytesInPerSecond: network?.in, bytesOutPerSecond: network?.out,
            linkCCores: cores?.values.reduce(0, +),
            linkCMemory: current.processes.map { $0.values.reduce(0) { $0 + $1.memory } },
            appCores: current.app.flatMap { cores?[$0] },
            appMemory: current.app.flatMap { current.processes?[$0]?.memory },
            gpuPercent: current.gpuPercent,
            gpuMemoryUsed: current.gpuMemoryUsed)
        programs = cores.map { cores in
            (current.processes ?? [:]).reduce(into: [:]) { programs, entry in
                let (pid, process) = entry
                programs[pid] = Program(name: process.name, parent: process.parent, cores: cores[pid] ?? 0, memory: process.memory)
            }
        }
    }

    private static func loads(_ previous: [SystemSample.Core]?, _ current: [SystemSample.Core]?) -> [Double]? {
        guard let previous, let current, previous.count == current.count else { return nil }
        var passed = false
        let loads = zip(previous, current).map { before, after -> Double in
            let idle = Double(after.idle &- before.idle)
            let total = idle + Double(after.user &- before.user) + Double(after.system &- before.system)
                + Double(after.nice &- before.nice)
            guard total > 0 else { return 0 }
            passed = true
            return (total - idle) / total
        }
        return passed ? loads : nil
    }

    private static func rates(_ previous: [String: SystemSample.Interface]?, _ current: [String: SystemSample.Interface]?,
                              over seconds: TimeInterval) -> (in: Double, out: Double)? {
        guard let previous, let current, seconds > 0 else { return nil }
        let most = fastestBytesPerSecond * seconds
        var bytesIn = 0.0, bytesOut = 0.0
        for (name, after) in current {
            guard let before = previous[name] else { continue }
            let received = Double(after.bytesIn &- before.bytesIn)
            let sent = Double(after.bytesOut &- before.bytesOut)
            if received <= most { bytesIn += received }
            if sent <= most { bytesOut += sent }
        }
        return (bytesIn / seconds, bytesOut / seconds)
    }

    /// Each process's CPU time between the samples over the time between them. A process not there before counts its
    /// time only if it started since: an older one brought its past with it. One that has gone counts nothing.
    private static func cores(_ previous: SystemSample, _ current: SystemSample) -> [pid_t: Double]? {
        let seconds = current.time - previous.time
        guard let before = previous.processes, let after = current.processes, seconds > 0 else { return nil }
        return after.reduce(into: [:]) { cores, entry in
            let (pid, process) = entry
            // The same number with another start time is another process.
            if let old = before[pid], old.started == process.started {
                cores[pid] = max(0, process.cpuTime - old.cpuTime) / seconds
            } else {
                cores[pid] = process.started > previous.time ? process.cpuTime / seconds : 0
            }
        }
    }
}
