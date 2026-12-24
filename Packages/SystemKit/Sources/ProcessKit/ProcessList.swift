import Darwin
import Foundation

/// One running process. Everything but the ID can be missing for processes of other users.
public struct RunningProcess: Codable, Sendable, Hashable, Identifiable {
    public var pid: Int32
    public var parent: Int32
    public var user: UInt32
    public var name: String
    /// Where its program is. Empty if macOS doesn't say.
    public var path: String
    /// Microseconds since 1970. Together with `pid` this names one process for good, because IDs are
    /// used again. Nil if it can't be read.
    public var started: UInt64?

    public var id: Int32 {
        pid
    }

    public init(pid: Int32, parent: Int32, user: UInt32, name: String, path: String, started: UInt64?) {
        self.pid = pid
        self.parent = parent
        self.user = user
        self.name = name
        self.path = path
        self.started = started
    }

    /// The outermost app the program is part of, so helper processes are counted with their app.
    public var appPath: String? {
        guard let end = path.range(of: ".app/") else { return nil }
        return String(path[..<path.index(before: end.upperBound)])
    }

    /// What a person would call it.
    public var displayName: String {
        guard let appPath else { return name }
        let utf8 = appPath.utf8
        let start = utf8.lastIndex(of: UInt8(ascii: "/")).map { utf8.index(after: $0) } ?? utf8.startIndex
        let end = appPath.hasSuffix(".app") ? utf8.index(utf8.endIndex, offsetBy: -4) : utf8.endIndex
        return String(decoding: utf8[start ..< end], as: UTF8.self)
    }

    /// Still the very same one, and not another with the same number.
    public func isSame(as other: RunningProcess) -> Bool {
        pid == other.pid && path == other.path && started != nil && started == other.started
    }

    public var isMine: Bool {
        user == getuid()
    }
}

public enum ProcessList {
    public static func identifiers() -> [Int32] {
        // The number can grow between the two calls.
        let estimate = max(0, proc_listallpids(nil, 0))
        var pids = [Int32](repeating: 0, count: Int(estimate) + 256)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.stride))
        return pids.prefix(Int(max(0, count))).filter { $0 > 0 }
    }

    public static func current() -> [RunningProcess] {
        let pids = identifiers()
        var result: [RunningProcess] = []
        result.reserveCapacity(pids.count)
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(4 * MAXPATHLEN)) { buffer in
            for pid in pids {
                if let process = process(pid, pathBuffer: buffer) { result.append(process) }
            }
        }
        return result
    }

    public static func process(_ pid: Int32) -> RunningProcess? {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: Int(4 * MAXPATHLEN)) { buffer in
            process(pid, pathBuffer: buffer)
        }
    }

    static func process(_ pid: Int32, pathBuffer: UnsafeMutableBufferPointer<UInt8>) -> RunningProcess? {
        var path = ""
        let length = proc_pidpath(pid, pathBuffer.baseAddress, UInt32(pathBuffer.count))
        if length > 0 { path = String(decoding: pathBuffer.prefix(Int(length)), as: UTF8.self) }
        /// The kernel keeps only 15 or 31 characters of the name, so the file's name is better.
        func name(_ short: String) -> String {
            guard !path.isEmpty else { return short }
            let utf8 = path.utf8
            let start = utf8.lastIndex(of: UInt8(ascii: "/")).map { utf8.index(after: $0) } ?? utf8.startIndex
            return String(decoding: utf8[start...], as: UTF8.self)
        }

        var full = proc_bsdinfo()
        if read(pid, PROC_PIDTBSDINFO, into: &full) {
            let started = full.pbi_start_tvsec * 1_000_000 + full.pbi_start_tvusec
            return RunningProcess(
                pid: pid, parent: Int32(full.pbi_ppid), user: full.pbi_uid,
                name: name(text(full.pbi_name).isEmpty ? text(full.pbi_comm) : text(full.pbi_name)),
                path: path, started: started
            )
        }
        var short = proc_bsdshortinfo()
        guard read(pid, PROC_PIDT_SHORTBSDINFO, into: &short) else { return nil }
        return RunningProcess(
            pid: pid, parent: Int32(short.pbsi_ppid), user: short.pbsi_uid, name: name(text(short.pbsi_comm)),
            path: path, started: nil
        )
    }

    /// The command line it was started with. Only for the user's own processes: it can hold secrets.
    public static func arguments(of pid: Int32) -> [String] {
        var name = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&name, 3, &buffer, &size, nil, 0) == 0, size > 4 else { return [] }
        return arguments(in: buffer.prefix(size))
    }

    /// Layout: argument count, program path, padding, then the arguments, each ending in a zero.
    static func arguments(in buffer: ArraySlice<UInt8>) -> [String] {
        let bytes = Array(buffer)
        guard bytes.count > 4 else { return [] }
        let count = bytes.withUnsafeBytes { Int($0.loadUnaligned(as: Int32.self)) }
        guard count > 0, count < 100_000 else { return [] }
        var index = 4
        while index < bytes.count, bytes[index] != 0 {
            index += 1
        }
        while index < bytes.count, bytes[index] == 0 {
            index += 1
        }
        var result: [String] = []
        while result.count < count, index < bytes.count {
            let end = bytes[index...].firstIndex(of: 0) ?? bytes.count
            result.append(String(decoding: bytes[index ..< end], as: UTF8.self))
            index = end + 1
        }
        return result
    }

    // MARK: Helpers

    static func read<T: BitwiseCopyable>(_ pid: Int32, _ flavor: Int32, into value: inout T) -> Bool {
        let size = Int32(MemoryLayout<T>.size)
        return proc_pidinfo(pid, flavor, 0, &value, size) == size
    }

    static func text(_ tuple: some BitwiseCopyable) -> String {
        withUnsafeBytes(of: tuple) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
