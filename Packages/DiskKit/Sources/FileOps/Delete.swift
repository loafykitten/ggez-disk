import Darwin
import DiskKit
import Foundation

/// What a permanent deletion will remove. Shown to the user, then followed to the letter.
public struct DeletionPlan: Sendable {
    public struct Item: Sendable {
        public var item: FileItem
        var listing: Listing
    }

    public var items: [Item] = []
    /// Items that can't be deleted, and why.
    public var problems: [OperationResult] = []

    public var itemCount: Int {
        items.reduce(0) { $0 + $1.listing.itemCount }
    }

    public var size: Int64 {
        items.reduce(0) { $0 + $1.listing.allocated }
    }
}

public extension FileOperations {
    /// Lists everything that would be deleted. Changes nothing.
    func planDeletion(of items: [FileItem]) -> DeletionPlan {
        let items = Self.withoutNested(items)
        var plan = DeletionPlan()
        update {
            $0.phase = .preparing
            $0.itemsTotal = items.count
        }
        for item in items {
            do throws(OperationError) {
                if isCancelled { throw .cancelled }
                let parent = try locate(item)
                let listing = try Listing(of: item.name, in: parent, isCancelled: { isCancelled })
                guard item.matches(listing.root) else { throw .changed }
                guard !listing.isLocked else { throw .locked }
                plan.items.append(.init(item: item, listing: listing))
            } catch {
                plan.problems.append(OperationResult(item: item, outcome: .failed(error)))
            }
            update { $0.itemsDone += 1 }
        }
        return plan
    }

    /// Deletes exactly what's in the plan. Can't be undone.
    func deletePermanently(_ plan: DeletionPlan) -> [OperationResult] {
        update {
            $0 = OperationProgress()
            $0.phase = .deleting
            $0.itemsTotal = plan.itemCount
        }
        return plan.items.map { planned in
            if isCancelled { return OperationResult(item: planned.item, outcome: .failed(.cancelled)) }
            update { $0.name = planned.item.name }
            do throws(OperationError) {
                try delete(planned.item, listing: planned.listing)
                return OperationResult(item: planned.item, outcome: .deleted)
            } catch {
                return OperationResult(item: planned.item, outcome: .failed(error))
            }
        }
    }

    private func delete(_ item: FileItem, listing: Listing) throws(OperationError) {
        let parent = try locate(item)
        // Renaming resets this time, so it has to be compared before the item is moved aside.
        let current = try parent.info(of: item.name).st_ctimespec
        guard touched.contains(item.fileID) || (current.tv_sec == listing.root.changed.tv_sec
            && current.tv_nsec == listing.root.changed.tv_nsec)
        else { throw .changed }
        hook?(.checked, item.path)

        // 1. Move it aside into a private folder next to it. This is a single atomic step, so
        //    from here on nothing can be swapped in under the item's old name.
        let id = UUID()
        let aside = Journal.Entry.folderName(.deleting, id)
        guard mkdirat(parent.raw, aside, 0o700) == 0 else { throw .from(errno: errno) }
        let staging: Descriptor
        do throws(OperationError) {
            staging = try parent.folder(aside)
            try journal.add(Journal.Entry(purpose: .deleting, id: id, folder: staging, itemName: item.name))
        } catch {
            unlinkat(parent.raw, aside, AT_REMOVEDIR)
            throw error
        }
        /// Only works while the folder is empty. Otherwise the note has to stay as well.
        func finish() -> Bool {
            guard unlinkat(parent.raw, aside, AT_REMOVEDIR) == 0 else { return false }
            journal.remove(id)
            return true
        }
        let asidePath = item.parent + "/" + aside
        guard renameatx_np(parent.raw, item.name, staging.raw, item.name, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            _ = finish()
            throw .from(errno: code)
        }
        hook?(.setAside, item.path)

        /// 2. Make sure it's what was scanned, with exactly the contents the user confirmed.
        func putBack(_ reason: OperationError) throws(OperationError) -> Never {
            guard renameatx_np(staging.raw, item.name, parent.raw, item.name, UInt32(RENAME_EXCL)) == 0, finish()
            else { throw .leftAside(asidePath) }
            throw reason
        }
        do throws(OperationError) {
            let now = try Listing(of: item.name, in: staging)
            guard item.matches(now.root),
                  now.root.matches(listing.root, compareChanged: false, touched: touched) else { throw .changed }
        } catch {
            try putBack(error)
        }
        if isCancelled { try putBack(.cancelled) }
        hook?(.verifiedAside, item.path)

        // 3. Remove what's on the list, and nothing else. Each file first goes into a folder no
        //    other program has open, is checked there, and only then deleted. A program that
        //    already had one of these files open can still write to it; nothing can prevent that.
        let binName = UUID().uuidString
        guard mkdirat(staging.raw, binName, 0o700) == 0 else { try putBack(.from(errno: errno)) }
        var kept = 0
        do throws(OperationError) {
            let bin = try staging.folder(binName)
            kept = try remove(listing.root, from: staging, bin: bin, device: staging.info().st_dev)
        } catch {
            kept = listing.itemCount
        }
        let isBinEmpty = unlinkat(staging.raw, binName, AT_REMOVEDIR) == 0
        guard isBinEmpty else { throw .leftAside(asidePath) }
        if kept > 0 { try putBack(.partlyDeleted(remaining: kept)) }
        guard finish() else { throw .leftAside(asidePath) }
    }

    /// Returns how many items had to be left.
    private func remove(
        _ entry: Listing.Entry, from folder: Descriptor, bin: Descriptor, device: dev_t
    ) throws(OperationError) -> Int {
        // Stop between files. What's left is put back where it was.
        if isCancelled { return entry.totalCount }
        if entry.isFolder {
            let info: stat
            do throws(OperationError) {
                info = try folder.info(of: entry.name)
            } catch {
                return error == .missing ? 0 : 1
            }
            guard entry.isSameItem(as: info), info.st_dev == device,
                  let inside = try? folder.folder(entry.name), let opened = try? inside.info(),
                  opened.st_ino == entry.fileID, opened.st_dev == device
            else { return 1 }
            var kept = 0
            for child in entry.children {
                kept += try remove(child, from: inside, bin: bin, device: device)
            }
            if kept > 0 { return kept + 1 }
            // Refuses when something new has appeared inside.
            guard unlinkat(folder.raw, entry.name, AT_REMOVEDIR) == 0 else { return 1 }
        } else {
            let name = "item"
            guard renameatx_np(folder.raw, entry.name, bin.raw, name, UInt32(RENAME_EXCL)) == 0 else {
                return errno == ENOENT ? 0 : 1
            }
            guard let info = try? bin.info(of: name), entry.isSameItem(as: info), info.st_dev == device,
                  info.st_size == entry.size, info.st_mtimespec.tv_sec == entry.modified.tv_sec,
                  info.st_mtimespec.tv_nsec == entry.modified.tv_nsec, unlinkat(bin.raw, name, 0) == 0
            else {
                // Not what was confirmed, or it can't be deleted. Back it goes.
                try rename(name, from: bin, to: folder, as: entry.name)
                return 1
            }
            if entry.links > 1 { touch(entry.fileID) }
            hook?(.deletedOne, entry.name)
        }
        update { $0.itemsDone += 1 }
        return 0
    }

    // MARK: Interrupted work

    /// Puts an item back that was set aside for deletion when the app stopped.
    func putBack(_ work: Journal.Unfinished) throws(OperationError) {
        guard work.entry.purpose == .deleting else { throw .missing }
        if let refusal = policy.refusal(forDestination: work.parent) { throw .refused(refusal) }
        let staging = try work.open()
        let parent = try Descriptor.folder(work.parent)
        for name in try staging.names() {
            // Files that were in the middle of being deleted lost their name.
            let isBin = UUID(uuidString: name) != nil
            if isBin, unlinkat(staging.raw, name, AT_REMOVEDIR) == 0 { continue }
            try rename(name, from: staging, to: parent, as: isBin ? work.entry.itemName + " (recovered)" : name)
        }
        guard unlinkat(parent.raw, work.folderName, AT_REMOVEDIR) == 0 else { throw .from(errno: errno) }
        journal.remove(work.id)
    }

    /// Puts an unfinished copy in the Trash. The original was never touched.
    func discardUnfinishedCopy(_ work: Journal.Unfinished) throws(OperationError) {
        guard work.entry.purpose == .copying else { throw .missing }
        if let refusal = policy.refusal(forDestination: work.parent) { throw .refused(refusal) }
        let folder = try work.open()
        let item = try FileItem(
            path: work.folder, fileSystem: folder.fileSystem(), fileID: work.entry.folderID, kind: .directory
        )
        _ = try putInTrash(item, in: Descriptor.folder(work.parent))
        journal.remove(work.id)
    }
}

extension FileOperations {
    /// Moves without ever replacing anything, adding a number to the name if it's taken.
    @discardableResult
    func rename(
        _ name: String, from source: Descriptor, to target: Descriptor, as wanted: String? = nil
    ) throws(OperationError) -> String {
        let wanted = wanted ?? name
        let base = (wanted as NSString).deletingPathExtension
        let suffix = (wanted as NSString).pathExtension
        for attempt in 1 ... 10000 {
            let candidate = attempt == 1 ? wanted : base + " \(attempt)" + (suffix.isEmpty ? "" : "." + suffix)
            if renameatx_np(source.raw, name, target.raw, candidate, UInt32(RENAME_EXCL)) == 0 { return candidate }
            switch errno {
            case EEXIST, ENOTEMPTY: continue
            case ENOTSUP, EINVAL:
                if try renameOverPlaceholder(name, from: source, to: target, as: candidate) { return candidate }
            default: throw .from(errno: errno)
            }
        }
        throw .unsupported("There are too many items with the same name in the destination.")
    }

    /// For drives without an exclusive rename, such as exFAT: claim the name with an empty item of
    /// our own first. Another program would have to replace that empty file in the instant between
    /// the last two calls for anything to be overwritten.
    private func renameOverPlaceholder(
        _ name: String, from source: Descriptor, to target: Descriptor, as candidate: String
    ) throws(OperationError) -> Bool {
        let isFolder = try source.info(of: name).st_mode & S_IFMT == S_IFDIR
        if isFolder {
            guard mkdirat(target.raw, candidate, 0o700) == 0 else {
                if errno == EEXIST { return false }
                throw .from(errno: errno)
            }
        } else {
            let made = openat(target.raw, candidate, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            guard made >= 0 else {
                if errno == EEXIST { return false }
                throw .from(errno: errno)
            }
            close(made)
        }
        func isStillOurs() -> Bool {
            guard let info = try? target.info(of: candidate) else { return false }
            return isFolder ? info.st_mode & S_IFMT == S_IFDIR : info.st_mode & S_IFMT == S_IFREG && info.st_size == 0
        }
        guard isStillOurs() else { return false }
        // Replacing a folder only works while it's empty.
        guard renameat(source.raw, name, target.raw, candidate) == 0 else {
            let code = errno
            if isStillOurs() { unlinkat(target.raw, candidate, isFolder ? AT_REMOVEDIR : 0) }
            throw .from(errno: code)
        }
        return true
    }

    /// Deletes what a failed copy created, and leaves anything else that turned up.
    func removeCopy(of entry: Listing.Entry, in folder: Descriptor, device: dev_t) {
        guard let info = try? folder.info(of: entry.name), info.st_mode & S_IFMT == entry.type, info.st_dev == device
        else { return }
        guard entry.isFolder else {
            unlinkat(folder.raw, entry.name, 0)
            unlinkat(folder.raw, "._" + entry.name, 0)
            return
        }
        if let inside = try? folder.folder(entry.name) {
            fchmod(inside.raw, 0o700) // Copied permissions may not allow changes.
            for child in entry.children {
                removeCopy(of: child, in: inside, device: device)
            }
        }
        unlinkat(folder.raw, entry.name, AT_REMOVEDIR)
        unlinkat(folder.raw, "._" + entry.name, 0)
    }
}
