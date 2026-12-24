import CryptoKit
import Darwin
import DiskKit
import Foundation

/// What a move will do, and what the user should know first.
public struct MovePlan: Sendable {
    public struct Item: Sendable {
        public var item: FileItem
        var listing: Listing
    }

    public var destination: String
    var destinationID: UInt64
    var destinationSystem: FileSystemID
    public var isSameDrive: Bool
    public var items: [Item] = []
    public var problems: [OperationResult] = []
    /// Things the copy won't keep, in plain words.
    public var warnings: [String] = []
    public var bytesToCopy: Int64 = 0

    public var itemCount: Int {
        items.reduce(0) { $0 + $1.listing.itemCount }
    }
}

private struct DriveAbilities {
    var hasLinks: Bool
    var hasPermissions: Bool
    var largestFile: Int64
    var available: Int64

    init(_ folder: Descriptor, path: String) throws(OperationError) {
        var info = statfs()
        guard fstatfs(folder.raw, &info) == 0 else { throw .from(errno: errno) }
        guard info.f_flags & UInt32(MNT_RDONLY) == 0 else { throw .unsupported("That drive is read-only.") }
        let format = withUnsafeBytes(of: info.f_fstypename) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let isSimple = ["msdos", "exfat"].contains(format)
        hasLinks = !isSimple
        hasPermissions = !isSimple && !["smbfs", "ntfs", "webdav", "ftp"].contains(format)
        largestFile = format == "msdos" ? 4_294_967_295 : .max
        available = Volume.availableSpace(at: path) ?? Int64(info.f_bavail) * Int64(info.f_bsize)
    }
}

public extension FileOperations {
    /// Checks that everything can go to `destination`. Changes nothing.
    func planMove(of items: [FileItem], to destination: String) throws(OperationError) -> MovePlan {
        if let refusal = policy.refusal(forDestination: destination) { throw .refused(refusal) }
        let folder = try Descriptor.folder(destination)
        let system = try folder.fileSystem()
        let abilities = try DriveAbilities(folder, path: destination)
        guard faccessat(folder.raw, ".", W_OK, 0) == 0 else { throw .needsAdministrator }

        var plan = try MovePlan(
            destination: destination, destinationID: folder.info().st_ino, destinationSystem: system,
            isSameDrive: items.allSatisfy { $0.fileSystem == system },
        )
        update {
            $0.phase = .preparing
            $0.itemsTotal = items.count
        }
        var losesPermissions = false, splitsLinks = false
        for item in items {
            do throws(OperationError) {
                if isCancelled { throw .cancelled }
                let parent = try locate(item)
                try refuseInside(item, destination: folder)
                if try parent.info().st_ino == folder.info().st_ino, item.fileSystem == system {
                    throw .unsupported("This is already in that folder.")
                }
                let listing = try Listing(of: item.name, in: parent, isCancelled: { isCancelled })
                guard !listing.isLocked else { throw .locked }
                if item.fileSystem != system {
                    guard !listing.hasUndownloaded else { throw .notDownloaded }
                    guard !listing.hasSpecialFiles else {
                        throw .unsupported("This contains special system files that can't be copied.")
                    }
                    guard listing.largestFile <= abilities.largestFile else {
                        throw .unsupported("That drive's format (FAT32) can't hold files over 4 GB.")
                    }
                    guard abilities.hasLinks || !listing.root.containsSymlink else {
                        throw .unsupported("This contains links, which that drive's format can't keep.")
                    }
                    plan.bytesToCopy += listing.logical
                    splitsLinks = splitsLinks || listing.hasLinks
                    losesPermissions = losesPermissions || !abilities.hasPermissions
                }
                plan.items.append(.init(item: item, listing: listing))
            } catch {
                plan.problems.append(OperationResult(item: item, outcome: .failed(error)))
            }
            update { $0.itemsDone += 1 }
        }
        // Room for folders and bookkeeping as well as contents.
        let needed = plan.bytesToCopy + plan.bytesToCopy / 100 + Int64(plan.itemCount) * 4096 + 1_000_000
        if plan.bytesToCopy > 0, needed > abilities.available {
            throw .notEnoughSpace(needed: needed, available: abilities.available)
        }
        if losesPermissions {
            plan.warnings.append("That drive's format doesn't keep file permissions.")
        }
        if splitsLinks {
            plan.warnings.append("Some files are linked together to share space. They become separate copies.")
        }
        return plan
    }

    func move(_ plan: MovePlan) -> [OperationResult] {
        update {
            $0 = OperationProgress()
            $0.itemsTotal = plan.itemCount
            $0.bytesTotal = plan.bytesToCopy * 2 // Written once, read back once.
        }
        return plan.items.map { planned in
            if isCancelled { return OperationResult(item: planned.item, outcome: .failed(.cancelled)) }
            update { $0.name = planned.item.name }
            do throws(OperationError) {
                let folder = try Descriptor.folder(plan.destination)
                guard try folder.info().st_ino == plan.destinationID,
                      try folder.fileSystem() == plan.destinationSystem
                else { throw .unsupported("The destination changed. Choose it again.") }
                if let refusal = policy.refusal(forDestination: plan.destination) { throw .refused(refusal) }
                try refuseInside(planned.item, destination: folder)
                let outcome = try planned.item.fileSystem == plan.destinationSystem
                    ? renameItem(planned.item, to: folder, at: plan.destination)
                    : copyThenTrash(planned.item, listing: planned.listing, to: folder, at: plan.destination)
                return OperationResult(item: planned.item, outcome: outcome)
            } catch {
                return OperationResult(item: planned.item, outcome: .failed(error))
            }
        }
    }

    /// A folder can't be moved into itself.
    private func refuseInside(_ item: FileItem, destination: Descriptor) throws(OperationError) {
        guard item.kind == .directory, try destination.fileSystem() == item.fileSystem else { return }
        var current = destination
        var last: UInt64 = 0
        while true {
            let info = try current.info()
            if info.st_ino == item.fileID { throw .unsupported("A folder can't be moved into itself.") }
            if info.st_ino == last { return } // ".." of the top folder is itself.
            last = info.st_ino
            guard let up = try? Descriptor(openat(current.raw, "..", O_RDONLY | O_DIRECTORY | O_CLOEXEC)),
                  let system = try? up.fileSystem(), system == item.fileSystem
            else { return }
            current = up
        }
    }

    // MARK: Same drive

    private func renameItem(
        _ item: FileItem, to folder: Descriptor, at destination: String,
    ) throws(OperationError) -> OperationResult.Outcome {
        let parent = try locate(item)
        hook?(.checked, item.path)
        let name = try rename(item.name, from: parent, to: folder)
        guard try item.matches(folder.info(of: name)) else {
            // Something else was swapped in at the last moment. It goes back.
            guard renameatx_np(folder.raw, name, parent.raw, item.name, UInt32(RENAME_EXCL)) == 0
            else { throw .leftAside(destination + "/" + name) }
            throw .changed
        }
        return .movedOnSameDrive(to: destination + "/" + name)
    }

    // MARK: Another drive

    private func copyThenTrash(
        _ item: FileItem, listing: Listing, to folder: Descriptor, at destination: String,
    ) throws(OperationError) -> OperationResult.Outcome {
        let parent = try locate(item)
        hook?(.checked, item.path)

        // 1. Copy into a hidden folder of our own.
        let id = UUID()
        let partial = Journal.Entry.copyingPrefix + id.uuidString
        guard mkdirat(folder.raw, partial, 0o700) == 0 else { throw .from(errno: errno) }
        let staging: Descriptor
        do {
            staging = try folder.folder(partial)
            try journal.add(Journal.Entry(
                id: id, purpose: .copying, folder: destination + "/" + partial, folderID: staging.info().st_ino,
                fileSystem: folder.fileSystem(), original: item.path, date: .now,
            ))
        } catch {
            unlinkat(folder.raw, partial, AT_REMOVEDIR)
            throw error
        }
        func cleanUp() {
            if (try? removeOwnFolder(partial, in: folder)) != nil { journal.remove(id) }
        }

        let published: String
        do throws(OperationError) {
            // 2. Each file is hashed while copying and read back from the drive to compare.
            try copy(listing.root, from: parent, to: staging)
            hook?(.copied, item.path)
            let copied = try Listing(of: item.name, in: staging)
            try compare(listing.root, copied.root)
            try flush(staging)

            // 3. Did the original change while it was being copied?
            let now = try Listing(of: item.name, in: parent)
            guard now.root.matches(listing.root, compareChanged: true) else { throw .changed }

            // 4. Give it its real name.
            published = try rename(item.name, from: staging, to: folder)
        } catch {
            cleanUp()
            throw error
        }
        let result = destination + "/" + published
        cleanUp()
        hook?(.published, item.path)

        /// 5. The copy is complete. The original goes to the Trash, never straight to deletion, and
        ///    only when the copy is certain to have reached the drive.
        func keep(_ reason: String) -> OperationResult.Outcome {
            .copied(to: result, originalKeptBecause: reason)
        }
        update { $0.phase = .finishing }
        do throws(OperationError) {
            try flush(folder)
        } catch {
            return keep("The drive couldn't confirm that the copy is safely stored.")
        }
        if isCancelled { return keep("You cancelled after the copy was finished.") }
        guard let now = try? Listing(of: item.name, in: parent),
              now.root.matches(listing.root, compareChanged: true)
        else { return keep("The original changed while it was being copied.") }
        hook?(.beforeTrashingSource, item.path)
        do throws(OperationError) {
            _ = try locate(item)
            return try .moved(to: result, trashedAt: putInTrash(item))
        } catch {
            return keep(error.message)
        }
    }

    /// Asks the drive itself, not just macOS, to finish writing.
    private func flush(_ folder: Descriptor) throws(OperationError) {
        guard fcntl(folder.raw, F_FULLFSYNC) != -1 else { throw .from(errno: errno) }
    }

    private func copy(
        _ entry: Listing.Entry, from source: Descriptor, to target: Descriptor,
    ) throws(OperationError) {
        if isCancelled { throw .cancelled }
        guard try entry.isSameItem(as: source.info(of: entry.name)) else { throw .changed }
        switch entry.type {
        case S_IFDIR:
            guard mkdirat(target.raw, entry.name, 0o700) == 0 else { throw .from(errno: errno) }
            let from = try source.folder(entry.name), into = try target.folder(entry.name)
            guard try entry.isSameItem(as: from.info()) else { throw .changed }
            for child in entry.children {
                try copy(child, from: from, to: into)
            }
            // Last, because adding files would change the folder's date.
            try copyMetadata(from: from, to: into, name: entry.name)
        case S_IFLNK:
            let link = try linkTarget(entry.name, in: source)
            guard symlinkat(link, target.raw, entry.name) == 0 else { throw .from(errno: errno) }
            guard try linkTarget(entry.name, in: target) == link else { throw .copyMismatch(entry.name) }
        case S_IFREG:
            try copyFile(entry, from: source, to: target)
        default:
            throw .unsupported("This contains special system files that can't be copied.")
        }
        update { $0.itemsDone += 1 }
    }

    private func linkTarget(_ name: String, in folder: Descriptor) throws(OperationError) -> [CChar] {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        guard readlinkat(folder.raw, name, &buffer, Int(PATH_MAX)) >= 0 else { throw .from(errno: errno) }
        return buffer
    }

    private func copyFile(
        _ entry: Listing.Entry, from source: Descriptor, to target: Descriptor,
    ) throws(OperationError) {
        let input = try Descriptor(openat(source.raw, entry.name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK))
        guard try entry.isSameItem(as: input.info()) else { throw .changed }
        let output = try Descriptor(openat(
            target.raw, entry.name, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600,
        ))
        // Keeps the data out of the cache, so reading it back really reads the drive.
        _ = fcntl(output.raw, F_NOCACHE, 1)

        update { $0.phase = .copying }
        let written = try read(input, count: entry.size) { offset, bytes throws(OperationError) in
            try write(bytes, to: output, at: offset)
        }
        guard ftruncate(output.raw, entry.size) == 0 else { throw .from(errno: errno) }
        try copyMetadata(from: input, to: output, name: entry.name)
        guard fsync(output.raw) == 0 else { throw .from(errno: errno) }

        update { $0.phase = .verifying }
        let stored = try read(output, count: entry.size) { _, _ in }
        guard written == stored else { throw .copyMismatch(entry.name) }
    }

    /// Reads exactly `count` bytes in order and returns their hash.
    private func read(
        _ file: Descriptor, count: Int64, _ body: (Int64, UnsafeRawBufferPointer) throws(OperationError) -> Void,
    ) throws(OperationError) -> SHA256.Digest {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 4 << 20, alignment: 16384)
        defer { buffer.deallocate() }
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

    private func write(
        _ bytes: UnsafeRawBufferPointer, to file: Descriptor, at offset: Int64,
    ) throws(OperationError) {
        // Leave long runs of zeros unwritten, so sparse files stay small where the drive allows it.
        if bytes.count >= 1 << 16, bytes.allSatisfy({ $0 == 0 }) { return }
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

    /// Set by macOS itself on every file, so it can't be copied or compared.
    private static let ignoredAttributes: Set<String> = ["com.apple.provenance"]

    private func copyMetadata(from: Descriptor, to: Descriptor, name: String) throws(OperationError) {
        // Some drives can't store permissions; the user has been told. Everything else must arrive.
        if fcopyfile(from.raw, to.raw, nil, copyfile_flags_t(COPYFILE_METADATA)) != 0 {
            guard fcopyfile(from.raw, to.raw, nil, copyfile_flags_t(COPYFILE_XATTR)) == 0 else {
                throw errno == EINVAL || errno == ENOTSUP || errno == E2BIG
                    ? .unsupported("That drive can't keep extra information stored with “\(name)”.")
                    : .from(errno: errno)
            }
            let info = try from.info()
            var times = [info.st_atimespec, info.st_mtimespec]
            _ = futimens(to.raw, &times)
        }
        let original = try attributes(of: from), copied = try attributes(of: to)
        for (key, value) in original where copied[key] != value {
            throw .unsupported("That drive can't keep extra information stored with “\(name)”.")
        }
    }

    /// Extended attributes, which include tags and resource forks.
    private func attributes(of file: Descriptor) throws(OperationError) -> [String: Data] {
        let size = flistxattr(file.raw, nil, 0, 0)
        guard size >= 0 else {
            if errno == ENOTSUP { return [:] }
            throw .from(errno: errno)
        }
        guard size > 0 else { return [:] }
        var names = [CChar](repeating: 0, count: size)
        let length = flistxattr(file.raw, &names, size, 0)
        guard length >= 0 else { throw .from(errno: errno) }
        var result: [String: Data] = [:]
        for part in names.prefix(length).split(separator: 0) {
            let name = String(decoding: part.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if Self.ignoredAttributes.contains(name) { continue }
            let valueSize = fgetxattr(file.raw, name, nil, 0, 0, 0)
            guard valueSize >= 0 else { throw .from(errno: errno) }
            var value = Data(count: valueSize)
            let read = value.withUnsafeMutableBytes { fgetxattr(file.raw, name, $0.baseAddress, valueSize, 0, 0) }
            guard read == valueSize else { throw .changed }
            result[name] = value
        }
        return result
    }

    /// The whole copy has the same names, kinds and sizes. Contents were compared file by file.
    private func compare(_ original: Listing.Entry, _ copy: Listing.Entry) throws(OperationError) {
        // Drives without extended attributes keep them in companion "._" files.
        let extras = copy.children.filter { child in
            !(child.name.hasPrefix("._") && original.children.contains { "._" + $0.name == child.name })
                || original.children.contains { $0.name == child.name }
        }
        // String equality treats differently encoded accents as the same, which HFS+ relies on.
        guard original.type == copy.type, original.name == copy.name,
              original.isFolder || original.size == copy.size, original.children.count == extras.count
        else { throw .copyMismatch(original.name) }
        for (left, right) in zip(original.children.sorted { $0.name < $1.name }, extras.sorted { $0.name < $1.name }) {
            try compare(left, right)
        }
    }
}

extension Listing.Entry {
    var containsSymlink: Bool {
        type == S_IFLNK || children.contains(where: \.containsSymlink)
    }
}
