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
    /// Including resource forks, which `bytesToCopy` leaves out.
    public var spaceNeeded: Int64 = 0
    var keepsPermissions = true

    /// Items already on the destination drive are only renamed.
    public var renamedCount: Int {
        items.count { $0.item.fileSystem == destinationSystem }
    }

    public var copiedItems: [FileItem] {
        items.map(\.item).filter { $0.fileSystem != destinationSystem }
    }

    public var copiedCount: Int {
        items.count - renamedCount
    }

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
        let items = Self.withoutNested(items)
        let folder = try Descriptor.folder(destination)
        let system = try folder.fileSystem()
        let abilities = try DriveAbilities(folder, path: destination)
        guard faccessat(folder.raw, ".", W_OK, 0) == 0 else { throw .needsAdministrator }

        var plan = try MovePlan(
            destination: destination, destinationID: folder.info().st_ino, destinationSystem: system,
            isSameDrive: items.allSatisfy { $0.fileSystem == system }
        )
        plan.keepsPermissions = abilities.hasPermissions
        update {
            $0.phase = .preparing
            $0.itemsTotal = items.count
        }
        var losesPermissions = false, splitsLinks = false, needed: Int64 = 0
        for item in items {
            do throws(OperationError) {
                if isCancelled { throw .cancelled }
                let parent = try locate(item)
                try refuseInside(item, destination: folder)
                if try parent.info().st_ino == folder.info().st_ino, item.fileSystem == system {
                    throw .unsupported("This is already in that folder.")
                }
                let listing = try Listing(of: item.name, in: parent, isCancelled: { isCancelled })
                guard item.matches(listing.root) else { throw .changed }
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
                    plan.spaceNeeded += listing.needed
                    // Room for folders and bookkeeping as well as contents.
                    needed += listing.needed + listing.needed / 100 + Int64(listing.itemCount) * 4096 + 1_000_000
                    splitsLinks = splitsLinks || listing.hasLinks
                    losesPermissions = losesPermissions || !abilities.hasPermissions
                }
                plan.items.append(.init(item: item, listing: listing))
            } catch {
                plan.problems.append(OperationResult(item: item, outcome: .failed(error)))
            }
            update { $0.itemsDone += 1 }
        }
        if needed > abilities.available {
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
                    : copyThenTrash(planned, to: folder, plan: plan)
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
        _ item: FileItem, to folder: Descriptor, at destination: String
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
}

extension Listing.Entry {
    var containsSymlink: Bool {
        type == S_IFLNK || children.contains(where: \.containsSymlink)
    }
}
