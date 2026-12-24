import Darwin
import Foundation

/// A file or folder a process has open.
public struct OpenFile: Codable, Sendable, Hashable {
    public enum Use: String, Codable, Sendable {
        case open, writing, workingFolder, program
    }

    public var pid: Int32
    public var path: String
    public var use: Use
    public var device: Int32
    public var fileID: UInt64
    /// Space it takes on the drive, which can be much less than its length.
    public var allocated: Int64
    public var length: Int64

    public init(
        pid: Int32, path: String, use: Use, device: Int32, fileID: UInt64, allocated: Int64, length: Int64
    ) {
        self.pid = pid
        self.path = path
        self.use = use
        self.device = device
        self.fileID = fileID
        self.allocated = allocated
        self.length = length
    }
}

/// What was found, and how many processes couldn't be looked into.
public struct Inspection<Item: Codable & Sendable>: Codable, Sendable {
    public var items: [Item]
    public var processes: [RunningProcess]
    public var hiddenProcesses: Int
    /// The drive couldn't be looked at, so finding nothing means nothing.
    public var hasFailed = false

    public init(items: [Item], processes: [RunningProcess], hiddenProcesses: Int, hasFailed: Bool = false) {
        self.hasFailed = hasFailed
        self.items = items
        self.processes = processes
        self.hiddenProcesses = hiddenProcesses
    }
}

public enum OpenFiles {
    /// Everything that is open on the drive mounted at `mount`.
    public static func on(_ mount: String) -> Inspection<OpenFile> {
        var info = stat()
        guard stat(mount, &info) == 0 else {
            return Inspection(items: [], processes: [], hiddenProcesses: 0, hasFailed: true)
        }
        let device = info.st_dev
        // Covers programs and libraries loaded from the drive too, which have no descriptor.
        let users = Set(processes(using: mount))
        return inspect { pid, files in
            var found = files.filter { $0.device == device }
            if found.isEmpty, users.contains(pid) {
                found = [OpenFile(
                    pid: pid, path: mount, use: .program, device: device, fileID: 0, allocated: 0, length: 0
                )]
            }
            return found
        }
    }

    /// Files that were deleted but still take up space, because something has them open.
    public static func deleted() -> Inspection<OpenFile> {
        inspect(includesFolders: false) { _, files in files }
    }

    private static func inspect(
        includesFolders: Bool = true, _ choose: (Int32, [OpenFile]) -> [OpenFile]
    ) -> Inspection<OpenFile> {
        var items: [OpenFile] = [], owners: [RunningProcess] = [], hidden = 0
        for pid in ProcessList.identifiers() {
            guard let files = files(of: pid, onlyDeleted: !includesFolders) else {
                // Gone already, or not ours to look into.
                if kill(pid, 0) == 0 || errno == EPERM { hidden += 1 }
                continue
            }
            let chosen = choose(pid, files)
            guard !chosen.isEmpty, let process = ProcessList.process(pid) else { continue }
            items += chosen
            owners.append(process)
        }
        return Inspection(items: items, processes: owners, hiddenProcesses: hidden)
    }

    private static func processes(using mount: String) -> [Int32] {
        let type = UInt32(PROC_ALL_PIDS)
        let flags = UInt32(PROC_LISTPIDSPATH_PATH_IS_VOLUME)
        let size = proc_listpidspath(type, 0, mount, flags, nil, 0)
        guard size > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(size) / MemoryLayout<Int32>.stride + 64)
        let used = proc_listpidspath(
            type, 0, mount, flags, &pids, Int32(pids.count * MemoryLayout<Int32>.stride)
        )
        return pids.prefix(Int(max(0, used)) / MemoryLayout<Int32>.stride).filter { $0 > 0 }
    }

    /// Nil if macOS doesn't let us look.
    static func files(of pid: Int32, onlyDeleted: Bool) -> [OpenFile]? {
        guard let descriptors = descriptors(of: pid) else { return nil }
        var result: [OpenFile] = []
        for descriptor in descriptors where descriptor.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, descriptor.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size
            else { continue }
            let stat = info.pvip.vip_vi.vi_stat
            if onlyDeleted {
                guard stat.vst_nlink == 0, stat.vst_mode & S_IFMT == S_IFREG else { continue }
            }
            let isWriting = info.pfi.fi_openflags & UInt32(FWRITE) != 0
            result.append(file(pid, info.pvip, use: isWriting ? .writing : .open))
        }
        if !onlyDeleted {
            var folders = proc_vnodepathinfo()
            if ProcessList.read(pid, PROC_PIDVNODEPATHINFO, into: &folders),
               folders.pvi_cdir.vip_vi.vi_stat.vst_ino != 0
            {
                result.append(file(pid, folders.pvi_cdir, use: .workingFolder))
            }
        }
        return result
    }

    private static func file(_ pid: Int32, _ info: vnode_info_path, use: OpenFile.Use) -> OpenFile {
        let stat = info.vip_vi.vi_stat
        return OpenFile(
            pid: pid, path: ProcessList.text(info.vip_path), use: use, device: Int32(bitPattern: stat.vst_dev),
            fileID: stat.vst_ino, allocated: stat.vst_blocks * 512, length: stat.vst_size
        )
    }

    static func descriptors(of pid: Int32) -> [proc_fdinfo]? {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return nil }
        var list = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 32)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &list, Int32(list.count * stride))
        guard used > 0 else { return nil }
        return Array(list.prefix(Int(used) / stride))
    }

    /// The folder a process is working in.
    public static func workingFolder(of pid: Int32) -> String? {
        var folders = proc_vnodepathinfo()
        guard ProcessList.read(pid, PROC_PIDVNODEPATHINFO, into: &folders) else { return nil }
        let path = ProcessList.text(folders.pvi_cdir.vip_path)
        return path.isEmpty ? nil : path
    }
}
