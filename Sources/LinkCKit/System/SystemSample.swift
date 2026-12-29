import Foundation

/// How hard macOS is finding it to give out memory, as the kernel itself rates it.
public enum MemoryPressure: Int32, Sendable {
    case normal = 1
    case warning = 2
    case critical = 4
}

/// One look at the Mac and at linkC's processes. A part the kernel refused to give is nil.
public struct SystemSample: Equatable, Sendable {
    /// A core's tick counters since boot; they wrap at 32 bits.
    public struct Core: Equatable, Sendable {
        public var user: UInt32
        public var system: UInt32
        public var idle: UInt32
        public var nice: UInt32

        public init(user: UInt32, system: UInt32, idle: UInt32, nice: UInt32) {
            self.user = user
            self.system = system
            self.idle = idle
            self.nice = nice
        }
    }

    /// An interface's byte counters. The kernel cuts them to 32 bits for an app like this one.
    public struct Interface: Equatable, Sendable {
        public var bytesIn: UInt32
        public var bytesOut: UInt32

        public init(bytesIn: UInt32, bytesOut: UInt32) {
            self.bytesIn = bytesIn
            self.bytesOut = bytesOut
        }
    }

    public struct Process: Equatable, Sendable {
        /// CPU time used since it started, in seconds.
        public var cpuTime: TimeInterval
        /// When it started, on the sample's clock.
        public var started: TimeInterval
        /// Memory it holds, as Activity Monitor counts it.
        public var memory: UInt64
        /// The process that started it.
        public var parent: pid_t
        public var name: String

        public init(cpuTime: TimeInterval, started: TimeInterval, memory: UInt64, parent: pid_t = 0, name: String = "") {
            self.cpuTime = cpuTime
            self.started = started
            self.memory = memory
            self.parent = parent
            self.name = name
        }
    }

    /// When the sample was taken, in seconds on a clock that only goes forward.
    public var time: TimeInterval
    public var cores: [Core]?
    public var memoryUsed: UInt64?
    public var memoryTotal: UInt64?
    public var swapUsed: UInt64?
    public var pressure: MemoryPressure?
    /// The `en` interfaces, by name.
    public var interfaces: [String: Interface]?
    /// linkC and every process under it.
    public var processes: [pid_t: Process]?
    /// linkC itself, among `processes`.
    public var app: pid_t?
    /// GPU device utilization percentage (0–100), if an IOAccelerator reports it.
    public var gpuPercent: Int?
    /// GPU system memory in use, in bytes, if reported.
    public var gpuMemoryUsed: UInt64?

    public init(time: TimeInterval, cores: [Core]? = nil, memoryUsed: UInt64? = nil, memoryTotal: UInt64? = nil,
                swapUsed: UInt64? = nil, pressure: MemoryPressure? = nil, interfaces: [String: Interface]? = nil,
                processes: [pid_t: Process]? = nil, app: pid_t? = nil,
                gpuPercent: Int? = nil, gpuMemoryUsed: UInt64? = nil) {
        self.time = time
        self.cores = cores
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.swapUsed = swapUsed
        self.pressure = pressure
        self.interfaces = interfaces
        self.processes = processes
        self.app = app
        self.gpuPercent = gpuPercent
        self.gpuMemoryUsed = gpuMemoryUsed
    }
}
