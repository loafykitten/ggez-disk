import Darwin
import DiskKit
import Foundation

/// A complete record of an item and everything inside it, taken right before acting on it.
/// Permanent deletion only ever removes what is on such a list.
struct Listing {
    struct Entry {
        var name: String
        var type: mode_t
        var fileID: UInt64
        var size: Int64
        var allocated: Int64
        var modified: timespec
        var changed: timespec
        var links: UInt16
        var flags: UInt32
        var children: [Entry] = []

        init(name: String, info: stat) {
            self.name = name
            type = info.st_mode & S_IFMT
            fileID = info.st_ino
            size = info.st_size
            allocated = info.st_blocks * 512
            modified = info.st_mtimespec
            changed = info.st_ctimespec
            links = info.st_nlink
            flags = info.st_flags
        }

        var isFolder: Bool {
            type == S_IFDIR
        }

        func isSameItem(as info: stat) -> Bool {
            info.st_mode & S_IFMT == type && info.st_ino == fileID
        }

        /// Same item with the same contents. Renaming an item changes its own "changed" time,
        /// so that is only compared for what's inside.
        ///
        /// `touched` holds files this operation changed itself: removing one hardlink updates the
        /// "changed" time of all the others.
        func matches(_ other: Entry, compareChanged: Bool, touched: Set<UInt64> = []) -> Bool {
            guard type == other.type, fileID == other.fileID, children.count == other.children.count,
                  modified.tv_sec == other.modified.tv_sec, modified.tv_nsec == other.modified.tv_nsec,
                  isFolder || size == other.size
            else { return false }
            if compareChanged, !touched.contains(fileID),
               changed.tv_sec != other.changed.tv_sec || changed.tv_nsec != other.changed.tv_nsec
            { return false }
            return zip(children, other.children).allSatisfy {
                $0.name == $1.name && $0.matches($1, compareChanged: true, touched: touched)
            }
        }

        var totalCount: Int {
            children.reduce(1) { $0 + $1.totalCount }
        }

        func visitAll(_ body: (Entry) throws -> Void) rethrows {
            try body(self)
            for child in children {
                try child.visitAll(body)
            }
        }
    }

    var root: Entry
    var itemCount = 0
    var allocated: Int64 = 0
    /// Bytes to read and write when copying.
    var logical: Int64 = 0
    /// Room needed at the destination, including resource forks.
    var needed: Int64 = 0
    var isLocked = false
    var hasUndownloaded = false
    var hasSpecialFiles = false
    var hasLinks = false
    var largestFile: Int64 = 0

    /// Lists `name` inside `parent`. Fails if anything at all can't be read.
    init(of name: String, in parent: Descriptor, isCancelled: () -> Bool = { false }) throws(OperationError) {
        let info = try parent.info(of: name)
        let device = try parent.info().st_dev
        root = try Self.read(name, info, in: parent, device: device, isCancelled: isCancelled)
        var seen: Set<UInt64> = []
        var count = 0, allocated: Int64 = 0, logical: Int64 = 0, needed: Int64 = 0, largest: Int64 = 0
        var locked = false, cloud = false, special = false, links = false
        root.visitAll { entry in
            count += 1
            if entry.flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND | SF_RESTRICTED) != 0 {
                locked = true
            }
            if entry.flags & UInt32(SF_DATALESS) != 0 { cloud = true }
            switch entry.type {
            case S_IFREG:
                logical += entry.size
                needed += max(entry.size, entry.allocated)
                largest = max(largest, entry.size)
                if entry.links > 1 { links = true }
                if seen.insert(entry.fileID).inserted { allocated += entry.allocated }
            case S_IFDIR, S_IFLNK: break
            default: special = true
            }
        }
        (itemCount, self.allocated, self.logical, largestFile) = (count, allocated, logical, largest)
        self.needed = needed
        (isLocked, hasUndownloaded, hasSpecialFiles, hasLinks) = (locked, cloud, special, links)
    }

    private static func read(
        _ name: String, _ info: stat, in parent: Descriptor, device: dev_t, isCancelled: () -> Bool
    ) throws(OperationError) -> Entry {
        if isCancelled() { throw .cancelled }
        // Something mounted inside belongs to another drive.
        guard info.st_dev == device else { throw .refused(.containsDrive) }
        var entry = Entry(name: name, info: info)
        guard entry.isFolder else { return entry }
        let folder: Descriptor
        let names: [String]
        do throws(OperationError) {
            folder = try parent.folder(name)
            guard try entry.isSameItem(as: folder.info()) else { throw .changed }
            names = try folder.names().sorted()
        } catch {
            throw error == .needsAdministrator ? .unreadable : error
        }
        entry.children.reserveCapacity(names.count)
        for child in names {
            try entry.children.append(read(
                child, folder.info(of: child), in: folder, device: device, isCancelled: isCancelled
            ))
        }
        return entry
    }
}
