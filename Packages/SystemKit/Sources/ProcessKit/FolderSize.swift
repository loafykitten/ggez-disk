import Darwin
import Foundation

/// What a file or folder takes on its drive.
public struct FolderSize: Codable, Sendable, Equatable {
    public var path: String
    public var allocated: Int64
    public var items: Int
    /// Parts that couldn't be read.
    public var unreadable: Int

    public init(path: String, allocated: Int64 = 0, items: Int = 0, unreadable: Int = 0) {
        self.path = path
        self.allocated = allocated
        self.items = items
        self.unreadable = unreadable
    }

    /// Doesn't follow links or enter other drives, and reads no file's contents. Copies that share
    /// their storage are counted in full.
    ///
    /// Every folder is opened from the one above it, never by its path. So nobody can swap a folder
    /// for a link halfway and lead this somewhere else, which matters when it runs as root.
    /// `refusesLinks`: also refuse links in the path to the starting point.
    public static func measure(
        _ path: String, refusesLinks: Bool = false, isCancelled: () -> Bool = { false }
    ) -> FolderSize {
        guard path.hasPrefix("/"), !path.contains("\0") else { return FolderSize(path: path) }
        // Looking at a file that's only in iCloud must not download it.
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        )
        var walk = Walk(result: FolderSize(path: path))
        let flags = O_RDONLY | O_CLOEXEC | O_NONBLOCK | (refusesLinks ? O_NOFOLLOW_ANY : O_NOFOLLOW)
        let descriptor = open(path, flags)
        var info = stat()
        guard descriptor >= 0 else {
            // A link, or a file that may not be opened, can still say how big it is.
            if !refusesLinks, lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFDIR {
                walk.count(info)
            } else {
                walk.result.unreadable += 1
            }
            return walk.result
        }
        guard fstat(descriptor, &info) == 0 else {
            close(descriptor)
            walk.result.unreadable += 1
            return walk.result
        }
        walk.device = info.st_dev
        walk.count(info)
        if info.st_mode & S_IFMT == S_IFDIR { walk.run(descriptor, isCancelled) } else { close(descriptor) }
        return walk.result
    }

    /// A loop with its own list of open folders. Calling itself for every level would need more stack
    /// than background threads have.
    private struct Walk {
        /// Each level holds one folder open. Apps start with room for 256 open files.
        static let deepest: Int = {
            var limit = rlimit()
            guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 100 }
            if limit.rlim_cur < 10240 {
                limit.rlim_cur = min(10240, limit.rlim_max)
                guard setrlimit(RLIMIT_NOFILE, &limit) == 0 else { return 100 }
            }
            // Several walks can run at once, and the program needs some for itself.
            return min(1500, Int(limit.rlim_cur) / 6)
        }()

        var result: FolderSize
        var device: dev_t = 0
        /// Files with several names take their space once.
        var seen: Set<UInt64> = []
        private var open: [UnsafeMutablePointer<DIR>] = []

        init(result: FolderSize) {
            self.result = result
        }

        mutating func count(_ info: stat) {
            result.items += 1
            if info.st_nlink > 1, info.st_mode & S_IFMT == S_IFREG, !seen.insert(info.st_ino).inserted { return }
            result.allocated += info.st_blocks * 512
        }

        /// Takes over the descriptor.
        private mutating func enter(_ descriptor: Int32) {
            guard open.count < Self.deepest, let list = fdopendir(descriptor) else {
                close(descriptor)
                result.unreadable += 1
                return
            }
            open.append(list)
        }

        mutating func run(_ descriptor: Int32, _ isCancelled: () -> Bool) {
            enter(descriptor)
            defer { open.forEach { closedir($0) } }
            while let list = open.last {
                errno = 0
                guard let entry = readdir(list) else {
                    if errno != 0 { result.unreadable += 1 }
                    closedir(open.removeLast())
                    continue
                }
                if result.items & 255 == 0, isCancelled() { return }
                withUnsafePointer(to: &entry.pointee.d_name) { field in
                    field.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { name in
                        if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { return }
                        item(name, in: dirfd(list))
                    }
                }
            }
        }

        private mutating func item(_ name: UnsafePointer<CChar>, in parent: Int32) {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                result.unreadable += 1
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { return count(info) }
            let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            var opened = stat()
            guard child >= 0, fstat(child, &opened) == 0 else {
                if child >= 0 { close(child) }
                count(info)
                result.unreadable += 1
                return
            }
            // Another drive can be mounted here. It has its own size.
            guard opened.st_dev == device else {
                close(child)
                return
            }
            count(opened)
            enter(child)
        }
    }
}
