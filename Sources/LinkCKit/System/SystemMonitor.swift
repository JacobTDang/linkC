import Foundation
import Observation

/// Keeps the system bar's words current while `setRunning(true)`, and does nothing at all otherwise. The
/// readings run off the main thread; only `content` is observed, and it changes only when the bar's words do.
@MainActor
@Observable
public final class SystemMonitor {
    public private(set) var content: SystemBarContent
    /// What each session takes, by its id; empty while nothing is read.
    public private(set) var loads: [String: SessionLoad] = [:]
    /// The sessions and terminals to tell apart: each one's title and the process it runs in.
    @ObservationIgnored public var sessions: @MainActor () -> [String: (title: String, process: pid_t)] = { [:] }

    @ObservationIgnored private let read: @Sendable () -> SystemSample
    @ObservationIgnored private let check: @Sendable () async -> APIReach
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let coreCount: Int
    @ObservationIgnored private let memoryTotal: UInt64
    @ObservationIgnored private var figures: SystemFigures?
    @ObservationIgnored private var reach = APIReach.checking
    /// The readings' loop and the API check's, while running.
    @ObservationIgnored private var loops: [Task<Void, Never>] = []

    public init(
        read: @escaping @Sendable () -> SystemSample = { SystemReader().sample() },
        check: @escaping @Sendable () async -> APIReach = { await APICheck().run() },
        clock: any Clock<Duration> = ContinuousClock(),
        coreCount: Int = ProcessInfo.processInfo.processorCount,
        memoryTotal: UInt64 = ProcessInfo.processInfo.physicalMemory
    ) {
        self.read = read
        self.check = check
        self.clock = clock
        self.coreCount = coreCount
        self.memoryTotal = memoryTotal
        content = SystemBarContent(figures: nil, api: .checking, coreCount: coreCount, memoryTotal: memoryTotal)
    }

    public func setRunning(_ running: Bool) {
        // Only a change does anything.
        guard running == loops.isEmpty else { return }
        if running {
            loops = [Task { await takeReadings() }, Task { await checkTheAPI() }]
        } else {
            loops.forEach { $0.cancel() }
            loops = []
            // Old figures would read as current ones when the bar shows again.
            figures = nil
            reach = .checking
            publish()
        }
    }

    /// A baseline, the first figures half a second on, so they do not average over the time the bar was hidden,
    /// then fresh ones every two seconds.
    private func takeReadings() async {
        var previous = await sample()
        var wait = Duration.milliseconds(500)
        while await sleep(wait) {
            let current = await sample()
            guard !Task.isCancelled else { return }
            figures = SystemFigures(from: previous, to: current)
            publish()
            previous = current
            wait = .seconds(2)
        }
    }

    private func checkTheAPI() async {
        var wait: Duration
        repeat {
            let answer = await check()
            guard !Task.isCancelled else { return }
            reach = answer
            publish()
            wait = answer == .unreachable ? .seconds(5) : .seconds(30)
        } while await sleep(wait)
    }

    /// False when the bar stopped running while it slept, which is the only error a clock's sleep throws.
    private func sleep(_ duration: Duration) async -> Bool {
        (try? await clock.sleep(for: duration, tolerance: duration / 10)) != nil
    }

    private func sample() async -> SystemSample {
        await Task.detached(priority: .utility) { [read] in read() }.value
    }

    private func publish() {
        let sessions = figures == nil ? [:] : sessions()
        let loads = SessionLoad.all(roots: sessions.mapValues(\.process), in: figures?.programs ?? [:])
        if loads != self.loads { self.loads = loads }
        let shares = loads.map { (title: sessions[$0]?.title ?? "", load: $1) }
        let new = SystemBarContent(figures: figures, api: reach, coreCount: coreCount, memoryTotal: memoryTotal, sessions: shares)
        if new != content { content = new }
    }
}
