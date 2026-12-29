import Darwin
import Foundation
import IOKit

/// The kernel readings behind the system bar: about a millisecond for a few hundred processes, and never on the
/// main thread. A reading the kernel refuses is left nil and logged once.
public struct SystemReader: Sendable {
    /// Kept: each `mach_host_self()` call takes another reference on the port.
    private static let host = mach_host_self()

    /// The process whose tree counts as linkC's.
    private let root: pid_t
    private let log: LogOnce
    /// Seconds in a mach tick: CPU times and start times come in ticks, 125/3 ns each on Apple silicon.
    private let secondsPerTick: Double

    public init() {
        self.init(root: getpid(), log: .shared)
    }

    init(root: pid_t, log: LogOnce) {
        self.root = root
        self.log = log
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        secondsPerTick = Double(timebase.numer) / Double(timebase.denom) / 1e9
    }

    public func sample() -> SystemSample {
        let time = Double(mach_absolute_time()) * secondsPerTick
        let gpu = gpuStats()
        return SystemSample(
            time: time, cores: cores(), memoryUsed: memoryUsed(),
            memoryTotal: value("hw.memsize", UInt64(0)), swapUsed: value("vm.swapusage", xsw_usage())?.xsu_used,
            pressure: pressure(), interfaces: interfaces(), processes: processes(), app: root,
            gpuPercent: gpu.utilization, gpuMemoryUsed: gpu.memory)
    }

    private func gpuStats() -> (utilization: Int?, memory: UInt64?) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else {
            return (nil, nil)
        }
        defer { IOObjectRelease(iterator) }
        var maxUtilization: Int?
        var totalMemory: UInt64?
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard let unmanaged = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
                  let stats = unmanaged.takeRetainedValue() as? [String: Any] else { continue }
            if let util = (stats["Device Utilization %"] as? NSNumber)?.intValue {
                let clamped = min(100, max(0, util))
                maxUtilization = max(maxUtilization ?? clamped, clamped)
            }
            if let mem = (stats["In use system memory"] as? NSNumber)?.uint64Value {
                totalMemory = (totalMemory ?? 0) + mem
            }
        }
        return (maxUtilization, totalMemory)
    }

    private func refused(_ what: String, _ why: String) {
        log.say("system bar: cannot read \(what): \(why)")
    }

    private func errorText() -> String {
        String(cString: strerror(errno))
    }

    private func value<T: BitwiseCopyable>(_ name: String, _ empty: T) -> T? {
        var value = empty
        var size = MemoryLayout<T>.size
        guard withUnsafeMutableBytes(of: &value, { sysctlbyname(name, $0.baseAddress, &size, nil, 0) }) == 0 else {
            refused(name, errorText())
            return nil
        }
        return value
    }

    /// The bytes a sysctl answers with. What it lists can grow between asking its size and reading it, so the
    /// buffer has room to spare.
    private func table(_ mib: [Int32], spare: Int, of what: String) -> [UInt8]? {
        var mib = mib
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0 else {
            refused(what, errorText())
            return nil
        }
        size += spare
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else {
            refused(what, errorText())
            return nil
        }
        buffer.removeSubrange(size...)
        return buffer
    }

    private func cores() -> [SystemSample.Core]? {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var length: mach_msg_type_number_t = 0
        let result = host_processor_info(Self.host, PROCESSOR_CPU_LOAD_INFO, &count, &info, &length)
        guard result == KERN_SUCCESS, let info else {
            refused("the processors' ticks", "kernel error \(result)")
            return nil
        }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(length) * vm_size_t(MemoryLayout<integer_t>.stride))
        }
        return (0..<Int(count)).map { core in
            let tick = { (state: Int32) in UInt32(bitPattern: info[core * Int(CPU_STATE_MAX) + Int(state)]) }
            return SystemSample.Core(user: tick(CPU_STATE_USER), system: tick(CPU_STATE_SYSTEM),
                                     idle: tick(CPU_STATE_IDLE), nice: tick(CPU_STATE_NICE))
        }
    }

    /// Used memory as Activity Monitor counts it: app memory, wired and compressed.
    private func memoryUsed() -> UInt64? {
        var statistics = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(Self.host, HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        guard result == KERN_SUCCESS, host_page_size(Self.host, &pageSize) == KERN_SUCCESS else {
            refused("the memory in use", "kernel error \(result)")
            return nil
        }
        let pages = Int64(statistics.internal_page_count) - Int64(statistics.purgeable_count)
            + Int64(statistics.wire_count) + Int64(statistics.compressor_page_count)
        return UInt64(max(0, pages)) * UInt64(pageSize)
    }

    private func pressure() -> MemoryPressure? {
        guard let level = value("kern.memorystatus_vm_pressure_level", Int32(0)) else { return nil }
        guard let pressure = MemoryPressure(rawValue: level) else {
            refused("the memory pressure", "unknown level \(level)")
            return nil
        }
        return pressure
    }

    /// The `en` interfaces only: a VPN's `utun` traffic crosses them too, so counting both would double it.
    private func interfaces() -> [String: SystemSample.Interface]? {
        guard let list = table([CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], spare: 4096, of: "the network counters") else {
            return nil
        }
        var interfaces: [String: SystemSample.Interface] = [:]
        list.withUnsafeBytes { bytes in
            var offset = 0
            // Each message starts with its length, and its type is the fourth byte.
            while offset + 4 <= bytes.count {
                let length = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
                guard length > 0, offset + length <= bytes.count else { break }
                if Int32(bytes[offset + 3]) == RTM_IFINFO2 {
                    let message = bytes.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var buffer = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if let pointer = if_indextoname(UInt32(message.ifm_index), &buffer) {
                        let name = String(cString: pointer)
                        if name.hasPrefix("en") {
                            interfaces[name] = SystemSample.Interface(
                                bytesIn: UInt32(truncatingIfNeeded: message.ifm_data.ifi_ibytes),
                                bytesOut: UInt32(truncatingIfNeeded: message.ifm_data.ifi_obytes))
                        }
                    }
                }
                offset += length
            }
        }
        return interfaces
    }

    /// `root` and every process under it. One that cannot be read (another user's, or gone by now) is skipped.
    private func processes() -> [pid_t: SystemSample.Process]? {
        let entrySize = MemoryLayout<kinfo_proc>.stride
        guard let list = table([CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0], spare: 64 * entrySize, of: "the process list") else {
            return nil
        }
        var children: [pid_t: [pid_t]] = [:]
        var commands: [pid_t: String] = [:]
        var parents: [pid_t: pid_t] = [:]
        list.withUnsafeBytes { bytes in
            for offset in stride(from: 0, to: bytes.count - entrySize + 1, by: entrySize) {
                let entry = bytes.loadUnaligned(fromByteOffset: offset, as: kinfo_proc.self)
                children[entry.kp_eproc.e_ppid, default: []].append(entry.kp_proc.p_pid)
                parents[entry.kp_proc.p_pid] = entry.kp_eproc.e_ppid
                commands[entry.kp_proc.p_pid] = withUnsafeBytes(of: entry.kp_proc.p_comm) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            }
        }
        var tree = [root]
        var next = 0
        while next < tree.count {
            let parent = tree[next]
            tree += (children[parent] ?? []).filter { $0 != parent }
            next += 1
        }
        var processes: [pid_t: SystemSample.Process] = [:]
        for pid in tree {
            guard let usage = ProcessSnooper.usage(of: pid) else { continue }
            let command = commands[pid] ?? ""
            // Only for an interpreter: reading a process's arguments is a call to the kernel of its own.
            let arguments = ProgramName.isInterpreter(command) ? ProcessSnooper.arguments(of: pid) ?? [] : []
            processes[pid] = SystemSample.Process(
                cpuTime: Double(usage.ri_user_time + usage.ri_system_time) * secondsPerTick,
                started: Double(usage.ri_proc_start_abstime) * secondsPerTick,
                memory: usage.ri_phys_footprint, parent: parents[pid] ?? 0,
                name: ProgramName.of(command, arguments: arguments))
        }
        return processes
    }
}
