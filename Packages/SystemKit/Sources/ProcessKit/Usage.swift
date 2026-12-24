import Darwin
import Foundation

/// What a process has used since it started.
public struct ProcessUsage: Codable, Sendable, Hashable {
    public var pid: Int32
    /// Nanoseconds of processor time.
    public var cpu: UInt64
    /// Memory that would be freed if it quit. The same number as in Activity Monitor.
    public var memory: UInt64
    public var bytesWritten: UInt64
    /// Nanojoules, estimated by macOS.
    public var energy: UInt64

    public init(pid: Int32, cpu: UInt64, memory: UInt64, bytesWritten: UInt64, energy: UInt64) {
        self.pid = pid
        self.cpu = cpu
        self.memory = memory
        self.bytesWritten = bytesWritten
        self.energy = energy
    }
}

public enum Usage {
    /// Processor time is counted in ticks of the machine's clock.
    private static let timebase: (Double) = {
        var info = mach_timebase_info()
        mach_timebase_info(&info)
        return Double(info.numer) / Double(max(1, info.denom))
    }()

    public static func all() -> Inspection<ProcessUsage> {
        var items: [ProcessUsage] = [], owners: [RunningProcess] = [], hidden = 0
        for pid in ProcessList.identifiers() {
            guard let process = ProcessList.process(pid) else { continue }
            guard let usage = usage(of: pid) else {
                hidden += 1
                continue
            }
            items.append(usage)
            owners.append(process)
        }
        return Inspection(items: items, processes: owners, hiddenProcesses: hidden)
    }

    public static func usage(of pid: Int32) -> ProcessUsage? {
        var info = rusage_info_v6()
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V6, $0)
            }
        }
        guard status == 0 else { return nil }
        return ProcessUsage(
            pid: pid, cpu: UInt64(Double(info.ri_user_time &+ info.ri_system_time) * timebase),
            memory: info.ri_phys_footprint, bytesWritten: info.ri_diskio_byteswritten, energy: info.ri_energy_nj
        )
    }
}
