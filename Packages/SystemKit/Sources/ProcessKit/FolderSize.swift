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
    public static func measure(_ path: String, isCancelled: () -> Bool = { false }) -> FolderSize {
        var result = FolderSize(path: path)
        guard path.hasPrefix("/"), !path.contains("\0") else { return result }
        // Looking at a file that's only in iCloud must not download it.
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        )
        var seen: Set<UInt64> = []
        path.withCString { start in
            var list: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: start), nil]
            guard let walk = fts_open(&list, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else {
                result.unreadable += 1
                return
            }
            defer { fts_close(walk) }
            while let entry = fts_read(walk) {
                if result.items & 255 == 0, isCancelled() { return }
                switch Int32(entry.pointee.fts_info) {
                case FTS_DP: continue
                case FTS_DNR, FTS_ERR, FTS_NS: result.unreadable += 1
                default:
                    guard let info = entry.pointee.fts_statp else { continue }
                    result.items += 1
                    // A file with several names takes its space once.
                    if info.pointee.st_nlink > 1, info.pointee.st_mode & S_IFMT == S_IFREG,
                       !seen.insert(info.pointee.st_ino).inserted
                    { continue }
                    result.allocated += info.pointee.st_blocks * 512
                }
            }
        }
        return result
    }
}
