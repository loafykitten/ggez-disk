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
        private struct Frame {
            var fd: Int32
            var pendingDirs: [[CChar]] = []
            /// Set only when `getattrlistbulk` isn't supported on this drive.
            var fallback: UnsafeMutablePointer<DIR>?
        }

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

        private static let bulkRequest = attrlist(
            bitmapcount: UInt16(ATTR_BIT_MAP_COUNT),
            reserved: 0,
            commonattr: attrgroup_t(ATTR_CMN_RETURNED_ATTRS)
                | attrgroup_t(ATTR_CMN_NAME)
                | attrgroup_t(ATTR_CMN_OBJTYPE)
                | attrgroup_t(ATTR_CMN_FILEID)
                | attrgroup_t(ATTR_CMN_ERROR),
            volattr: 0,
            dirattr: 0,
            fileattr: attrgroup_t(ATTR_FILE_LINKCOUNT) | attrgroup_t(ATTR_FILE_ALLOCSIZE),
            forkattr: 0
        )

        var result: FolderSize
        var device: dev_t = 0
        /// Files with several names take their space once.
        var seen: Set<UInt64> = []
        private var stack: [Frame] = []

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
            guard stack.count < Self.deepest else {
                close(descriptor)
                result.unreadable += 1
                return
            }
            stack.append(Frame(fd: descriptor))
        }

        private func closeFrame(_ frame: Frame) {
            if let dir = frame.fallback { closedir(dir) } else { close(frame.fd) }
        }

        mutating func run(_ descriptor: Int32, _ isCancelled: () -> Bool) {
            enter(descriptor)
            let bufferSize = 65536
            let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: bufferSize, alignment: 8)
            defer {
                buffer.deallocate()
                for frame in stack {
                    closeFrame(frame)
                }
                stack.removeAll()
            }
            var request = Self.bulkRequest
            while !stack.isEmpty {
                let top = stack.count - 1
                if let name = stack[top].pendingDirs.popLast() {
                    let parent = stack[top].fd
                    if result.items & 255 == 0, isCancelled() { return }
                    name.withUnsafeBufferPointer { ptr in
                        if let base = ptr.baseAddress { enterDirectory(base, in: parent) }
                    }
                    continue
                }
                if let dir = stack[top].fallback {
                    if !stepFallback(dir, isCancelled) { return }
                    continue
                }
                let fd = stack[top].fd
                var count: Int32
                repeat {
                    count = getattrlistbulk(fd, &request, buffer.baseAddress!, bufferSize, 0)
                } while count < 0 && errno == EINTR
                if count == 0 {
                    closeFrame(stack.removeLast())
                    continue
                }
                if count < 0 {
                    if errno == ENOTSUP || errno == EINVAL, let dir = fdopendir(fd) {
                        stack[top].fallback = dir
                        continue
                    }
                    result.unreadable += 1
                    closeFrame(stack.removeLast())
                    continue
                }
                if !decodeBatch(buffer: buffer, count: Int(count), parent: fd, top: top, isCancelled: isCancelled) {
                    return
                }
            }
        }

        private struct BulkRecord {
            var error: UInt32 = 0
            var namePtr: UnsafePointer<CChar>?
            var nameLen = 0
            var objType: UInt32 = 0
            var fileID: UInt64 = 0
            var hasFileID = false
            var linkCount: UInt32 = 1
            var hasLinkCount = false
            var allocSize: Int64 = 0
            var hasAlloc = false
        }

        private static func decodeRecord(
            base: UnsafeMutableRawPointer, offset: Int, recordEnd: Int
        ) -> BulkRecord? {
            var record = BulkRecord()
            var cursor = offset + 4
            let got = base.loadUnaligned(fromByteOffset: cursor, as: attribute_set_t.self)
            cursor += MemoryLayout<attribute_set_t>.size

            if got.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                guard cursor + 4 <= recordEnd else { return nil }
                record.error = base.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                cursor += 4
            }
            if got.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                guard cursor + MemoryLayout<attrreference_t>.size <= recordEnd else { return nil }
                let refStart = cursor
                let ref = base.loadUnaligned(fromByteOffset: cursor, as: attrreference_t.self)
                cursor += MemoryLayout<attrreference_t>.size
                let nameStart = refStart + Int(ref.attr_dataoffset)
                if ref.attr_length > 0, nameStart >= offset, nameStart + Int(ref.attr_length) <= recordEnd {
                    let ptr = (base + nameStart).assumingMemoryBound(to: CChar.self)
                    record.namePtr = UnsafePointer(ptr)
                    record.nameLen = strnlen(ptr, Int(ref.attr_length))
                }
            }
            if got.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                guard cursor + 4 <= recordEnd else { return nil }
                record.objType = base.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                cursor += 4
            }
            if got.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                guard cursor + 8 <= recordEnd else { return nil }
                record.fileID = base.loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                cursor += 8
                record.hasFileID = true
            }
            if got.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
                guard cursor + 4 <= recordEnd else { return nil }
                record.linkCount = base.loadUnaligned(fromByteOffset: cursor, as: UInt32.self)
                cursor += 4
                record.hasLinkCount = true
            }
            if got.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
                guard cursor + 8 <= recordEnd else { return nil }
                record.allocSize = base.loadUnaligned(fromByteOffset: cursor, as: Int64.self)
                record.hasAlloc = true
            }
            return record
        }

        private mutating func decodeBatch(
            buffer: UnsafeMutableRawBufferPointer, count: Int, parent: Int32, top: Int, isCancelled: () -> Bool
        ) -> Bool {
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            let limit = buffer.count
            for _ in 0 ..< count {
                if result.items & 255 == 0, isCancelled() { return false }
                guard offset + 4 <= limit else {
                    result.unreadable += 1
                    return true
                }
                let length = Int(base.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
                let recordEnd = offset + length
                guard length >= 4 + MemoryLayout<attribute_set_t>.size, recordEnd <= limit else {
                    result.unreadable += 1
                    return true
                }
                defer { offset = recordEnd }
                guard let record = Self.decodeRecord(base: base, offset: offset, recordEnd: recordEnd) else {
                    result.unreadable += 1
                    continue
                }

                if record.error != 0 {
                    result.unreadable += 1
                    continue
                }
                if record.objType == UInt32(VDIR.rawValue) {
                    if let namePtr = record.namePtr, record.nameLen > 0 {
                        var copy = [CChar](repeating: 0, count: record.nameLen + 1)
                        memcpy(&copy, namePtr, record.nameLen)
                        stack[top].pendingDirs.append(copy)
                    } else {
                        result.unreadable += 1
                    }
                } else if record.objType == UInt32(VREG.rawValue),
                          record.hasFileID, record.hasLinkCount, record.hasAlloc
                {
                    result.items += 1
                    if record.linkCount > 1, !seen.insert(record.fileID).inserted { continue }
                    result.allocated += record.allocSize
                } else if let namePtr = record.namePtr {
                    item(namePtr, in: parent)
                } else {
                    result.unreadable += 1
                }
            }
            return true
        }

        private mutating func stepFallback(_ list: UnsafeMutablePointer<DIR>, _ isCancelled: () -> Bool) -> Bool {
            errno = 0
            guard let entry = readdir(list) else {
                if errno != 0 { result.unreadable += 1 }
                closeFrame(stack.removeLast())
                return true
            }
            if result.items & 255 == 0, isCancelled() { return false }
            withUnsafePointer(to: &entry.pointee.d_name) { field in
                field.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { name in
                    if strcmp(name, ".") == 0 || strcmp(name, "..") == 0 { return }
                    item(name, in: dirfd(list))
                }
            }
            return true
        }

        private mutating func enterDirectory(_ name: UnsafePointer<CChar>, in parent: Int32) {
            let child = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            var opened = stat()
            guard child >= 0, fstat(child, &opened) == 0 else {
                if child >= 0 { close(child) }
                var info = stat()
                if fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { count(info) }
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

        private mutating func item(_ name: UnsafePointer<CChar>, in parent: Int32) {
            var info = stat()
            guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                result.unreadable += 1
                return
            }
            guard info.st_mode & S_IFMT == S_IFDIR else { return count(info) }
            enterDirectory(name, in: parent)
        }
    }
}
