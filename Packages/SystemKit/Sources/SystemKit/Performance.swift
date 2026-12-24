import Darwin
import Foundation
import ProcessKit

/// How busy the Mac is as a whole.
public struct SystemLoad: Sendable, Hashable {
    public enum Pressure: Sendable, Hashable {
        case normal, high, critical
    }

    /// 0 to 1, over all cores.
    public var cpu: Double
    public var memoryUsed: Int64
    public var memoryTotal: Int64
    /// Memory moved to the drive because it didn't fit.
    public var swapUsed: Int64
    public var pressure: Pressure

    public init(cpu: Double, memoryUsed: Int64, memoryTotal: Int64, swapUsed: Int64, pressure: Pressure) {
        self.cpu = cpu
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.swapUsed = swapUsed
        self.pressure = pressure
    }
}

/// What one app does, together with its helper processes.
public struct AppLoad: Sendable, Hashable, Identifiable {
    public var name: String
    public var path: String
    /// 1 is one core fully busy.
    public var cpu: Double
    public var memory: Int64
    /// Bytes per second.
    public var writing: Double
    /// Estimated by macOS.
    public var watts: Double
    public var pids: [Int32]

    public var id: String {
        path.isEmpty ? name : path
    }

    public init(name: String, path: String, cpu: Double, memory: Int64, writing: Double, watts: Double, pids: [Int32]) {
        self.name = name
        self.path = path
        self.cpu = cpu
        self.memory = memory
        self.writing = writing
        self.watts = watts
        self.pids = pids
    }
}

/// Turns running totals into "right now" by comparing with the measurement before.
public struct LoadMeter: Sendable {
    private struct Key: Hashable {
        var pid: Int32
        var started: UInt64?
    }

    private var before: [Key: ProcessUsage] = [:]
    private var measured: ContinuousClock.Instant?
    /// The same moment as microseconds since 1970, which is how start times are given.
    private var lastWallClock: UInt64?
    private var ticks: (busy: UInt64, all: UInt64)?

    public init() {}

    /// Nil the first time, when there's nothing to compare with.
    public mutating func apps(
        _ usage: Inspection<ProcessUsage>,
        at now: ContinuousClock.Instant = .now,
        clock: UInt64 = UInt64(Date.now.timeIntervalSince1970 * 1_000_000)
    ) -> [AppLoad]? {
        var current: [Key: ProcessUsage] = [:]
        current.reserveCapacity(usage.items.count)
        let aligned = usage.items.count == usage.processes.count
        var processMap: [Int32: RunningProcess]?
        var apps: [String: AppLoad] = [:]
        let seconds = measured.map { max(
            0.001,
            Double((now - $0).components.seconds) + Double((now - $0).components.attoseconds) / 1e18
        ) }
        for (index, item) in usage.items.enumerated() {
            let process: RunningProcess
            if aligned, usage.processes[index].pid == item.pid {
                process = usage.processes[index]
            } else {
                if processMap == nil {
                    processMap = Dictionary(usage.processes.map { ($0.pid, $0) }) { first, _ in first }
                }
                guard let found = processMap?[item.pid] else { continue }
                process = found
            }
            let key = Key(pid: item.pid, started: process.started)
            current[key] = item
            // One that started since did all of its work since. One that was only out of sight for a
            // moment didn't, and what it did before must not look like it happened just now.
            let old = before[key]
            let isNew = process.started.map { started in lastWallClock.map { started >= $0 } ?? false } ?? false
            func rate(_ currentValue: UInt64, _ earlierValue: UInt64) -> Double {
                guard let seconds, old != nil || isNew else { return 0 }
                return currentValue > earlierValue ? Double(currentValue - earlierValue) / seconds : 0
            }
            let appPath = process.appPath
            let place = appPath ?? process.path
            let name: String = if let appPath {
                Self.appDisplayName(appPath)
            } else {
                process.name
            }
            let id = place.isEmpty ? name : place
            let cpuRate = rate(item.cpu, old?.cpu ?? 0) / 1e9
            let writeRate = rate(item.bytesWritten, old?.bytesWritten ?? 0)
            let wattRate = rate(item.energy, old?.energy ?? 0) / 1e9
            let mem = Int64(clamping: item.memory)
            if apps[id] != nil {
                apps[id]!.cpu += cpuRate
                apps[id]!.memory += mem
                apps[id]!.writing += writeRate
                apps[id]!.watts += wattRate
                apps[id]!.pids.append(item.pid)
            } else {
                apps[id] = AppLoad(
                    name: name, path: place, cpu: cpuRate, memory: mem,
                    writing: writeRate, watts: wattRate, pids: [item.pid]
                )
            }
        }
        defer {
            before = current
            measured = now
            lastWallClock = clock
        }
        return measured == nil ? nil : Array(apps.values)
    }

    private static func appDisplayName(_ appPath: String) -> String {
        let utf8 = appPath.utf8
        let start = utf8.lastIndex(of: UInt8(ascii: "/")).map { utf8.index(after: $0) } ?? utf8.startIndex
        let end = appPath.hasSuffix(".app") ? utf8.index(utf8.endIndex, offsetBy: -4) : utf8.endIndex
        return String(decoding: utf8[start ..< end], as: UTF8.self)
    }

    public mutating func system() -> SystemLoad {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        var cpu = 0.0
        if status == KERN_SUCCESS {
            // User, system, idle, nice.
            let (user, system, idle, nice) = info.cpu_ticks
            let busy = UInt64(user) + UInt64(system) + UInt64(nice)
            let now = (busy: busy, all: busy + UInt64(idle))
            // The counters are 32 bits wide and start over now and then.
            if let ticks, now.all > ticks.all, now.busy >= ticks.busy {
                cpu = Double(now.busy - ticks.busy) / Double(now.all - ticks.all)
            }
            ticks = now
        }
        return Self.memory(host, cpu: cpu)
    }

    private static func memory(_ host: mach_port_t, cpu: Double) -> SystemLoad {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        _ = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        // As Activity Monitor adds it up: app memory, wired and compressed.
        let app = Int64(stats.internal_page_count) - Int64(stats.purgeable_count)
        let pages = max(0, app) + Int64(stats.wire_count) + Int64(stats.compressor_page_count)
        var swap = xsw_usage(), size = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &size, nil, 0)
        var level: Int32 = 1
        size = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0)
        return SystemLoad(
            cpu: cpu, memoryUsed: pages * Int64(getpagesize()),
            memoryTotal: Int64(ProcessInfo.processInfo.physicalMemory),
            swapUsed: Int64(swap.xsu_used), pressure: level >= 4 ? .critical : level >= 2 ? .high : .normal
        )
    }
}

/// Apple's estimate of the power the chip uses, from `powermetrics`.
public struct PowerSample: Sendable, Hashable {
    /// In watts.
    public var cpu: Double
    public var gpu: Double
    public var neural: Double
    public var total: Double
    /// "Nominal", "Moderate", "Heavy" and so on.
    public var heat: String?

    public init(cpu: Double, gpu: Double, neural: Double, total: Double, heat: String?) {
        self.cpu = cpu
        self.gpu = gpu
        self.neural = neural
        self.total = total
        self.heat = heat
    }

    public init?(_ data: Data) {
        // Several samples would be separated by zero bytes.
        let first = data.split(separator: 0, maxSplits: 1).first ?? data
        guard let list = try? PropertyListSerialization.propertyList(from: Data(first), format: nil) as? [String: Any],
              let processor = list["processor"] as? [String: Any],
              let total = (processor["combined_power"] as? NSNumber)?.doubleValue
        else { return nil }
        func watts(_ key: String) -> Double {
            ((processor[key] as? NSNumber)?.doubleValue ?? 0) / 1000
        }
        self.init(
            cpu: watts("cpu_power"), gpu: watts("gpu_power"), neural: watts("ane_power"), total: total / 1000,
            heat: list["thermal_pressure"] as? String
        )
    }
}
