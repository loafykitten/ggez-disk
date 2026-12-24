import CryptoKit
import Darwin
import DiskKit
import Foundation

/// Moving to another drive: copy, verify, and only then put the original in the Trash.
extension FileOperations {
    func copyThenTrash(
        _ planned: MovePlan.Item, to folder: Descriptor, plan: MovePlan
    ) throws(OperationError) -> OperationResult.Outcome {
        let item = planned.item, listing = planned.listing
        let parent = try locate(item)
        let started = time(nil)
        hook?(.checked, item.path)

        // 1. Copy into a hidden folder of our own.
        let id = UUID()
        let partial = Journal.Entry.folderName(.copying, id)
        guard mkdirat(folder.raw, partial, 0o700) == 0 else { throw .from(errno: errno) }
        let staging: Descriptor
        do throws(OperationError) {
            staging = try folder.folder(partial)
            try journal.add(Journal.Entry(purpose: .copying, id: id, folder: staging, itemName: item.name))
        } catch {
            unlinkat(folder.raw, partial, AT_REMOVEDIR)
            throw error
        }
        /// Removes only what this copy made. Anything else keeps the folder, and its note, alive.
        func cleanUp() {
            if let device = try? staging.info().st_dev { removeCopy(of: listing.root, in: staging, device: device) }
            let isOurs = (try? folder.info(of: partial).st_ino) == (try? staging.info().st_ino)
            if isOurs, unlinkat(folder.raw, partial, AT_REMOVEDIR) == 0 { journal.remove(id) }
        }

        let copied: Listing.Entry
        let published: String
        let ioBuffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 16384)
        defer { ioBuffer.deallocate() }
        do throws(OperationError) {
            // 2. Each file is hashed while copying and read back from the drive to compare.
            copied = try copy(
                listing.root, from: parent, to: staging, keepsPermissions: plan.keepsPermissions, buffer: ioBuffer
            )
            hook?(.copied, item.path)
            try flush(staging)
            try confirm(copied, named: item.name, in: staging)

            // 3. Did the original change while it was being copied?
            guard try isUnchanged(listing, item, in: parent, since: started) else { throw .changed }

            // 4. Give it its real name.
            published = try rename(item.name, from: staging, to: folder)
        } catch {
            cleanUp()
            throw error
        }
        cleanUp()
        let result = plan.destination + "/" + published
        hook?(.published, item.path)

        /// 5. The copy is complete. The original goes to the Trash, never straight to deletion, and
        ///    only when the copy is certain to have reached the drive and is still there.
        func keep(_ reason: String) -> OperationResult.Outcome {
            .copied(to: result, originalKeptBecause: reason)
        }
        let cancelReason = "You cancelled after the copy was finished."
        update { $0.phase = .finishing }
        do throws(OperationError) {
            try flush(folder)
        } catch {
            return keep("The drive couldn't confirm that the copy is safely stored.")
        }
        do throws(OperationError) {
            hook?(.beforeTrashingSource, item.path)
            try confirm(copied, named: published, in: folder)
            guard Volume.fileSystem(at: plan.destination) == plan.destinationSystem else { throw .changed }
            // Last of all, because reading a big copy back takes a while, and anything saved into the
            // original meanwhile isn't in the copy.
            guard try isUnchanged(listing, item, in: parent, since: started) else {
                return keep("The original changed while it was being copied.")
            }
            if isCancelled { return keep(cancelReason) }
            hook?(.committing, item.path)
            let trashed = try putInTrash(item, in: locate(item))
            touch(item.fileID)
            return .moved(to: result, trashedAt: trashed)
        } catch {
            return keep(error == .cancelled ? cancelReason : error.message)
        }
    }

    /// Asks the drive itself, not just macOS, to finish writing everything.
    private func flush(_ folder: Descriptor) throws(OperationError) {
        guard fcntl(folder.raw, F_FULLFSYNC) != -1,
              fsync_volume_np(folder.raw, SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT) == 0
        else { throw .from(errno: errno) }
    }

    // MARK: Checking

    private func isUnchanged(
        _ listing: Listing, _ item: FileItem, in parent: Descriptor, since started: time_t
    ) throws(OperationError) -> Bool {
        let now = try Listing(of: item.name, in: parent, isCancelled: { isCancelled })
        guard now.root.matches(listing.root, compareChanged: true, touched: touched) else { return false }
        // Older drive formats only record whole seconds, so a very recent edit might not show.
        var isUncertain = false
        now.root.visitAll { entry in
            if entry.changed.tv_nsec == 0, entry.modified.tv_nsec == 0, entry.changed.tv_sec >= started - 1 {
                isUncertain = true
            }
        }
        return !isUncertain
    }

    /// The copy still has everything it had when it was verified, and nothing more.
    private func confirm(
        _ copied: Listing.Entry, named name: String, in folder: Descriptor
    ) throws(OperationError) {
        let now = try Listing(of: name, in: folder, isCancelled: { isCancelled })
        try compare(copied, now.root, isTop: true)
    }

    private func compare(
        _ copied: Listing.Entry, _ now: Listing.Entry, isTop: Bool = false
    ) throws(OperationError) {
        // Drives without extended attributes keep them in companion "._" files.
        let names = Set(copied.children.map(\.name))
        let children = now.children.filter { child in
            !child.name.hasPrefix("._") || names.contains(child.name) || !names
                .contains(String(child.name.dropFirst(2)))
        }
        // String equality treats differently encoded accents as the same, which HFS+ relies on.
        guard copied.type == now.type, isTop || copied.name == now.name, copied.children.count == children.count,
              copied.isFolder || copied.size == now.size && copied.modified.tv_sec == now.modified.tv_sec
              && copied.modified.tv_nsec == now.modified.tv_nsec
        else { throw .copyMismatch(copied.name) }
        for (left, right) in zip(copied.children.sorted { $0.name < $1.name }, children.sorted { $0.name < $1.name }) {
            try compare(left, right)
        }
    }

    // MARK: Copying

    /// Copies one item with everything inside. Returns a record of the verified copy.
    private func copy(
        _ entry: Listing.Entry, from source: Descriptor, to target: Descriptor, keepsPermissions: Bool,
        buffer: UnsafeMutableRawBufferPointer
    ) throws(OperationError) -> Listing.Entry {
        if isCancelled { throw .cancelled }
        guard try entry.isSameItem(as: source.info(of: entry.name)) else { throw .changed }
        var children: [Listing.Entry] = []
        switch entry.type {
        case S_IFDIR:
            guard mkdirat(target.raw, entry.name, 0o700) == 0 else { throw .from(errno: errno) }
            let from = try source.folder(entry.name), into = try target.folder(entry.name)
            guard try entry.isSameItem(as: from.info()) else { throw .changed }
            children.reserveCapacity(entry.children.count)
            for child in entry.children {
                try children.append(
                    copy(child, from: from, to: into, keepsPermissions: keepsPermissions, buffer: buffer)
                )
            }
            // Last, because adding files would change the folder's date.
            try copyMetadata(from: from, to: into, name: entry.name, keepsPermissions: keepsPermissions)
            guard fsync(into.raw) == 0 else { throw .from(errno: errno) }
        case S_IFLNK:
            let link = try linkTarget(entry.name, in: source)
            guard symlinkat(link, target.raw, entry.name) == 0 else { throw .from(errno: errno) }
            guard try linkTarget(entry.name, in: target) == link else { throw .copyMismatch(entry.name) }
            // The link itself can carry tags and other attributes.
            let from = try Descriptor(openat(source.raw, entry.name, O_RDONLY | O_SYMLINK | O_CLOEXEC))
            let into = try Descriptor(openat(target.raw, entry.name, O_RDONLY | O_SYMLINK | O_CLOEXEC))
            try copyAttributes(from: from, to: into, name: entry.name)
        case S_IFREG:
            try copyFile(entry, from: source, to: target, keepsPermissions: keepsPermissions, buffer: buffer)
        default:
            throw .unsupported("This contains special system files that can't be copied.")
        }
        update { $0.itemsDone += 1 }
        var record = try Listing.Entry(name: entry.name, info: target.info(of: entry.name))
        record.children = children
        return record
    }

    private func linkTarget(_ name: String, in folder: Descriptor) throws(OperationError) -> [CChar] {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard readlinkat(folder.raw, name, &buffer, Int(PATH_MAX)) >= 0 else { throw .from(errno: errno) }
        return buffer
    }

    private func copyFile(
        _ entry: Listing.Entry, from source: Descriptor, to target: Descriptor, keepsPermissions: Bool,
        buffer: UnsafeMutableRawBufferPointer
    ) throws(OperationError) {
        let input = try Descriptor(openat(source.raw, entry.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        guard try entry.isSameItem(as: input.info()) else { throw .changed }
        let output = try Descriptor(openat(
            target.raw, entry.name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600
        ))
        // Keeps the data out of the cache, so reading it back really reads the drive.
        guard fcntl(output.raw, F_NOCACHE, 1) != -1 else {
            throw .unsupported("That drive doesn't let GGEZ System check its copies.")
        }

        update { $0.phase = .copying }
        let written = try read(input, count: entry.size, buffer: buffer) { offset, bytes throws(OperationError) in
            try write(bytes, to: output, at: offset)
        }
        guard ftruncate(output.raw, entry.size) == 0 else { throw .from(errno: errno) }
        try copyMetadata(from: input, to: output, name: entry.name, keepsPermissions: keepsPermissions)
        guard fsync(output.raw) == 0 else { throw .from(errno: errno) }

        update { $0.phase = .verifying }
        let stored = try read(output, count: entry.size, buffer: buffer) { _, _ in }
        guard written == stored else { throw .copyMismatch(entry.name) }
    }

    /// Reads exactly `count` bytes in order and returns their hash.
    private func read(
        _ file: Descriptor, count: Int64, buffer: UnsafeMutableRawBufferPointer,
        _ body: (Int64, UnsafeRawBufferPointer) throws(OperationError) -> Void
    ) throws(OperationError) -> SHA256.Digest {
        var hash = SHA256()
        var offset: Int64 = 0
        while true {
            if isCancelled { throw .cancelled }
            let length = pread(file.raw, buffer.baseAddress, buffer.count, offset)
            if length < 0 {
                if errno == EINTR { continue }
                throw .from(errno: errno)
            }
            if length == 0 { break }
            let bytes = UnsafeRawBufferPointer(rebasing: buffer[..<length])
            hash.update(bufferPointer: bytes)
            try body(offset, bytes)
            offset += Int64(length)
            guard offset <= count else { throw .changed }
            update { $0.bytesDone += Int64(length) }
        }
        guard offset == count else { throw .changed }
        return hash.finalize()
    }

    private static func isAllZero(_ bytes: UnsafeRawBufferPointer) -> Bool {
        guard let base = bytes.baseAddress else { return true }
        let count = bytes.count
        var offset = 0
        while offset + 32 <= count {
            let a = base.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
            let b = base.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self)
            let c = base.loadUnaligned(fromByteOffset: offset + 16, as: UInt64.self)
            let d = base.loadUnaligned(fromByteOffset: offset + 24, as: UInt64.self)
            if (a | b | c | d) != 0 { return false }
            offset += 32
        }
        while offset + 8 <= count {
            if base.loadUnaligned(fromByteOffset: offset, as: UInt64.self) != 0 { return false }
            offset += 8
        }
        while offset < count {
            if bytes[offset] != 0 { return false }
            offset += 1
        }
        return true
    }

    private func write(
        _ bytes: UnsafeRawBufferPointer, to file: Descriptor, at offset: Int64
    ) throws(OperationError) {
        // Leave long runs of zeros unwritten, so sparse files stay small where the drive allows it.
        if bytes.count >= 1 << 16, Self.isAllZero(bytes) { return }
        var done = 0
        while done < bytes.count {
            let length = pwrite(file.raw, bytes.baseAddress! + done, bytes.count - done, offset + Int64(done))
            if length < 0 {
                if errno == EINTR { continue }
                throw .from(errno: errno)
            }
            done += length
        }
    }

    // MARK: Metadata

    /// macOS manages these itself: where a file came from, and which apps the user let open it.
    private static let ignoredAttributes: Set<String> = ["com.apple.provenance", "com.apple.macl"]

    private func copyMetadata(
        from: Descriptor, to: Descriptor, name: String, keepsPermissions: Bool
    ) throws(OperationError) {
        let info = try from.info()
        try copyAttributes(from: from, to: to, name: name) {
            if keepsPermissions {
                fcopyfile(from.raw, to.raw, nil, copyfile_flags_t(COPYFILE_SECURITY)) == 0
            } else {
                // The user has been told that permissions are lost. Everything else must arrive.
                futimens(to.raw, [info.st_atimespec, info.st_mtimespec]) == 0
            }
        }
        let mode = try to.info().st_mode
        guard !keepsPermissions || mode & 0o777 == info.st_mode & 0o777
        else { throw .unsupported("That drive couldn't keep the permissions of “\(name)”.") }
    }

    /// Copies extended attributes, then whatever `finish` does, and only then makes sure that all
    /// attributes arrived. Later steps can change them.
    private func copyAttributes(
        from: Descriptor, to: Descriptor, name: String, finish: () -> Bool = { true }
    ) throws(OperationError) {
        let original = try attributes(of: from)
        let refusal = OperationError.unsupported("That drive can't keep extra information stored with “\(name)”.")
        if !original.isEmpty, fcopyfile(from.raw, to.raw, nil, copyfile_flags_t(COPYFILE_XATTR)) != 0 { throw refusal }
        guard finish() else { throw refusal }
        guard !original.isEmpty else { return }
        try copyDownloadMark(from: from, to: to)
        let copied = try attributes(of: to)
        guard original.allSatisfy({ copied[$0.key] == $0.value }) else { throw refusal }
    }

    /// The "downloaded from the internet" mark. Every `fcopyfile` call writes a new one with today's
    /// date and without the name of the app that downloaded it. Set directly, it stays as it was.
    private func copyDownloadMark(from: Descriptor, to: Descriptor) throws(OperationError) {
        let mark = "com.apple.quarantine"
        var value = [UInt8](repeating: 0, count: 4096)
        let length = fgetxattr(from.raw, mark, &value, value.count, 0, 0)
        guard length > 0, fsetxattr(to.raw, mark, value, length, 0, 0) != 0 else { return }
        // A read-only file has to be opened up for a moment.
        let mode = try to.info().st_mode & 0o7777
        fchmod(to.raw, mode | 0o200)
        fsetxattr(to.raw, mark, value, length, 0, 0)
        fchmod(to.raw, mode)
    }

    /// Names and hashes of extended attributes, which include tags and resource forks.
    private func attributes(of file: Descriptor) throws(OperationError) -> [String: SHA256.Digest] {
        let size = flistxattr(file.raw, nil, 0, 0)
        guard size >= 0 else {
            if errno == ENOTSUP { return [:] }
            throw .from(errno: errno)
        }
        guard size > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: size)
        let length = flistxattr(file.raw, &names, size, 0)
        guard length >= 0 else { throw .from(errno: errno) }
        var result: [String: SHA256.Digest] = [:]
        for part in names.prefix(length).split(separator: 0) {
            let name = String(decoding: part.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if Self.ignoredAttributes.contains(name) { continue }
            result[name] = try hash(attribute: name, of: file)
        }
        return result
    }

    private func hash(attribute name: String, of file: Descriptor) throws(OperationError) -> SHA256.Digest {
        let size = fgetxattr(file.raw, name, nil, 0, 0, 0)
        guard size >= 0 else { throw .from(errno: errno) }
        // Resource forks can be huge, and are the only kind that can be read in pieces.
        let isFork = name == XATTR_RESOURCEFORK_NAME
        var buffer = [UInt8](repeating: 0, count: max(1, isFork ? min(size, 4 << 20) : size))
        var hash = SHA256()
        var offset = 0
        while offset < size {
            if isCancelled { throw .cancelled }
            let read = fgetxattr(file.raw, name, &buffer, buffer.count, UInt32(offset), 0)
            guard read > 0 else { throw .changed }
            hash.update(data: buffer[..<read])
            offset += read
        }
        return hash.finalize()
    }
}
