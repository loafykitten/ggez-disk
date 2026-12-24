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
        hook?(.checked, item.path)

        // 1. Move it aside into a private folder next to it. This is a single atomic step, so
        //    from here on nothing can be swapped in under the item's old name.
        let id = UUID()
        let aside = Journal.Entry.deletingPrefix + id.uuidString
        guard mkdirat(parent.raw, aside, 0o700) == 0 else { throw .from(errno: errno) }
        let staging: Descriptor
        do {
            staging = try parent.folder(aside)
            try journal.add(Journal.Entry(
                id: id, purpose: .deleting, folder: item.parent + "/" + aside, folderID: staging.info().st_ino,
                fileSystem: item.fileSystem, original: item.path, date: .now,
            ))
        } catch {
            unlinkat(parent.raw, aside, AT_REMOVEDIR)
            throw error
        }
        func finish() {
            // Fails if anything is still inside, and then the note must stay too.
            if unlinkat(parent.raw, aside, AT_REMOVEDIR) == 0 { journal.remove(id) }
        }
        guard renameatx_np(parent.raw, item.name, staging.raw, item.name, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            finish()
            throw .from(errno: code)
        }
        hook?(.setAside, item.path)

        /// 2. Make sure it's what was scanned, with exactly the contents the user confirmed.
        func putBack(_ reason: OperationError) throws(OperationError) -> Never {
            guard renameatx_np(staging.raw, item.name, parent.raw, item.name, UInt32(RENAME_EXCL)) == 0 else {
                throw .leftAside(item.parent + "/" + aside + "/" + item.name)
            }
            finish()
            throw reason
        }
        do throws(OperationError) {
            let now = try Listing(of: item.name, in: staging)
            guard now.root.matches(listing.root, compareChanged: false) else { throw .changed }
        } catch {
            try putBack(error)
        }
        if isCancelled { try putBack(.cancelled) }
        hook?(.verifiedAside, item.path)

        // 3. Remove what's on the list, and nothing else. A program that already had one of these
        //    files open can still write to it at this point; nothing can prevent that.
        let kept = remove(listing.root, from: staging)
        if kept > 0 { try putBack(.partlyDeleted(remaining: kept)) }
        finish()
    }

    /// Returns how many items had to be left.
    private func remove(_ entry: Listing.Entry, from folder: Descriptor) -> Int {
        guard let info = try? folder.info(of: entry.name) else { return 0 }
        guard entry.isSameItem(as: info) else { return 1 }
        if entry.isFolder {
            guard let inside = try? folder.folder(entry.name), (try? inside.info().st_ino) == entry.fileID
            else { return 1 }
            var kept = 0
            for child in entry.children {
                kept += remove(child, from: inside)
            }
            if kept > 0 { return kept + 1 }
            // Refuses when something new has appeared inside.
            guard unlinkat(folder.raw, entry.name, AT_REMOVEDIR) == 0 else { return 1 }
        } else {
            guard info.st_size == entry.size, info.st_mtimespec.tv_sec == entry.modified.tv_sec,
                  info.st_mtimespec.tv_nsec == entry.modified.tv_nsec,
                  unlinkat(folder.raw, entry.name, 0) == 0
            else { return 1 }
        }
        update { $0.itemsDone += 1 }
        return 0
    }

    // MARK: Interrupted work

    /// Puts an item back that was set aside for deletion when the app stopped.
    func putBack(_ entry: Journal.Entry) throws(OperationError) {
        guard entry.purpose == .deleting, entry.isOurs else { throw .missing }
        if let refusal = policy.refusal(forDestination: (entry.original as NSString).deletingLastPathComponent) {
            throw .refused(refusal)
        }
        let staging = try Descriptor.folder(entry.folder)
        let parent = try Descriptor.folder((entry.folder as NSString).deletingLastPathComponent)
        for name in try staging.names() {
            try rename(name, from: staging, to: parent)
        }
        guard unlinkat(parent.raw, (entry.folder as NSString).lastPathComponent, AT_REMOVEDIR) == 0
        else { throw .from(errno: errno) }
        journal.remove(entry.id)
    }

    /// Removes an unfinished copy. The original was never touched.
    func discardUnfinishedCopy(_ entry: Journal.Entry) throws(OperationError) {
        guard entry.purpose == .copying, entry.isOurs else { throw .missing }
        if let refusal = policy.refusal(forDestination: (entry.folder as NSString).deletingLastPathComponent) {
            throw .refused(refusal)
        }
        let parent = try Descriptor.folder((entry.folder as NSString).deletingLastPathComponent)
        try removeOwnFolder((entry.folder as NSString).lastPathComponent, in: parent)
        journal.remove(entry.id)
    }
}

extension FileOperations {
    /// Moves without ever replacing anything, adding a number to the name if it's taken.
    @discardableResult
    func rename(_ name: String, from source: Descriptor, to target: Descriptor) throws(OperationError) -> String {
        let base = (name as NSString).deletingPathExtension
        let suffix = (name as NSString).pathExtension
        for attempt in 1 ... 10000 {
            let candidate = attempt == 1 ? name : base + " \(attempt)" + (suffix.isEmpty ? "" : "." + suffix)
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

    /// For drives without an exclusive rename: claim the name with an empty item of our own first.
    private func renameOverPlaceholder(
        _ name: String, from source: Descriptor, to target: Descriptor, as candidate: String,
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
        // Replacing a folder only works while it's empty, so this can't destroy anything.
        guard renameat(source.raw, name, target.raw, candidate) == 0 else {
            let code = errno
            unlinkat(target.raw, candidate, isFolder ? AT_REMOVEDIR : 0)
            throw .from(errno: code)
        }
        return true
    }

    /// Deletes a folder this app created and filled itself.
    func removeOwnFolder(_ name: String, in parent: Descriptor) throws(OperationError) {
        precondition(name.hasPrefix(Journal.Entry.copyingPrefix))
        try removeOwnContents(name, in: parent)
    }

    private func removeOwnContents(_ name: String, in parent: Descriptor) throws(OperationError) {
        let info = try parent.info(of: name)
        if info.st_mode & S_IFMT == S_IFDIR {
            let folder = try parent.folder(name)
            guard try folder.info().st_dev == parent.info().st_dev else { throw .refused(.containsDrive) }
            // Copied permissions may not allow changes; this copy is ours to change.
            fchmod(folder.raw, 0o700)
            for child in try folder.names() {
                try removeOwnContents(child, in: folder)
            }
            guard unlinkat(parent.raw, name, AT_REMOVEDIR) == 0 else { throw .from(errno: errno) }
        } else {
            guard unlinkat(parent.raw, name, 0) == 0 || errno == ENOENT else { throw .from(errno: errno) }
        }
    }
}
