import CBulkScan
import Foundation
import Synchronization

public struct ScanProgress: Sendable {
    public var files = 0
    public var folders = 0
    public var bytes: Int64 = 0
    public var unreadable = 0
    public var currentPath = ""

    public init() {}

    public var items: Int {
        files + folders
    }
}

public struct ScanResult: Sendable {
    public enum Outcome: Sendable, Equatable {
        case complete
        /// Stopped by the user. The tree holds what was found so far.
        case cancelled
        /// The drive went away during the scan.
        case disconnected
        /// Too many items to hold. The tree holds what was found so far.
        case tooLarge
    }

    public var tree: FileTree
    public var outcome: Outcome
    public var duration: Duration
    public var progress: ScanProgress
}

public enum ScanError: Error, Equatable {
    case cannotOpen(path: String, code: Int32)
    /// macOS wouldn't promise to leave iCloud files alone, so scanning might download them.
    case cannotPreventDownloads
}

/// Walks one volume or folder with several threads. Never follows links, never enters other
/// drives, never reads file contents, and never triggers an iCloud download.
public final class DiskScanner: Sendable {
    /// Extra children of the root for space that isn't in any file. Filled in by `VolumeAccounting`.
    public struct SyntheticItem: Sendable {
        public var name: String
        public init(name: String) {
            self.name = name
        }
    }

    public static let maximumItems = 12_000_000
    static let liveDepth = 3

    private struct Folder {
        var node: NodeID
        var path: String
        var fileID: UInt64?
        /// The closest folder that takes part in the live preview.
        var anchor: NodeID
        var depth: Int
    }

    private struct State {
        var tree: FileTree
        var queue: [Folder] = []
        var active = 0
        /// Taken from the queue, with nothing recorded yet.
        var inProgress: Set<NodeID> = []
        var progress = ScanProgress()
        var tooLarge = false
        /// The result was handed out without waiting for folders that never opened.
        var isAbandoned = false
    }

    public let rootPath: String
    private let synthetic: [SyntheticItem]
    private let workerCount: Int
    private let state: Mutex<State>
    private let condition = NSCondition()
    private let cancelled = Atomic<Bool>(false)
    private let started = Atomic<Bool>(false)
    private let opening = OpenTracker()
    private let onOpen: (@Sendable (String) -> Void)?

    /// `onOpen` runs right before each folder is opened, for tests that need a folder to be slow.
    public init(
        path: String, workers: Int = 6, synthetic: [SyntheticItem] = [], onOpen: (@Sendable (String) -> Void)? = nil
    ) throws(ScanError) {
        guard ggez_disable_materialization() == 0 else { throw .cannotPreventDownloads }
        // Links in the starting path are the user's choice. After this, none are followed.
        guard let resolved = realpath(path, nil) else { throw .cannotOpen(path: path, code: errno) }
        defer { free(resolved) }
        rootPath = String(cString: resolved)
        workerCount = max(1, workers)
        self.synthetic = synthetic
        self.onOpen = onOpen

        let descriptor = ggez_open_directory(rootPath)
        guard descriptor >= 0 else { throw .cannotOpen(path: path, code: errno) }
        defer { close(descriptor) }
        var identity = ggez_identity()
        guard ggez_identify(descriptor, &identity) == 0 else { throw .cannotOpen(path: path, code: errno) }

        let tree = FileTree(
            rootPath: rootPath, fileSystem: FileSystemID(identity), rootFileID: identity.file_id
        )
        state = Mutex(State(tree: tree, queue: [
            Folder(node: FileTree.root, path: rootPath, fileID: identity.file_id, anchor: FileTree.root, depth: 0),
        ]))
    }

    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
        condition.lock()
        condition.broadcast()
        condition.unlock()
    }

    public var progress: ScanProgress {
        state.withLock { $0.progress }
    }

    /// A folder macOS hasn't opened for a while, most likely because it's asking the user for permission.
    public func waitingFolder(atLeast limit: Duration = .seconds(3)) -> String? {
        opening.waiting(atLeast: limit)
    }

    /// A small tree of the biggest folders found so far, for showing while the scan runs.
    public func preview() -> FileTree {
        state.withLock { $0.tree.summary(depth: Self.liveDepth, limit: 40) }
    }

    /// Runs the scan on its own threads and waits for the result. Cancelling the task cancels the scan.
    public func run() async -> ScanResult {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Thread.detachNewThread { [self] in
                    continuation.resume(returning: runBlocking())
                }
            }
        } onCancel: {
            cancel()
        }
    }

    /// A scanner can only be used once.
    public func runBlocking() -> ScanResult {
        precondition(!started.exchange(true, ordering: .relaxed), "a DiskScanner can only run once")
        let clock = ContinuousClock()
        let start = clock.now
        let group = DispatchGroup()
        for _ in 0 ..< workerCount {
            group.enter()
            let thread = Thread { [self] in
                work()
                group.leave()
            }
            thread.stackSize = 1 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        var isLeftBehind = false
        // A folder that's waiting for the user's permission can't be interrupted. After a cancel, leave
        // it behind instead of making the user answer first.
        while group.wait(timeout: .now() + 0.1) == .timedOut {
            if cancelled.load(ordering: .relaxed), group.wait(timeout: .now() + 0.5) == .timedOut {
                isLeftBehind = true
                break
            }
        }

        var (tree, progress, tooLarge) = state.withLock { state in
            // Folders that were never opened are unknown, which isn't the same as empty.
            for node in state.queue.map(\.node) + state.inProgress {
                state.tree.setFlag(.unreadable, on: node)
            }
            state.isAbandoned = true
            state.queue = [] // A folder that never opens can keep this scanner around for a long time.
            let result = (state.tree, state.progress, state.tooLarge)
            state.tree = FileTree(rootPath: rootPath) // Avoids keeping two copies while refreshing.
            return result
        }
        tree.refresh()
        let outcome: ScanResult.Outcome = if !isLeftBehind,
                                             !rootIsPresent(tree)
        { // Looking could get stuck the same way.
            .disconnected
        } else if tooLarge {
            .tooLarge
        } else {
            cancelled.load(ordering: .relaxed) ? .cancelled : .complete
        }
        return ScanResult(tree: tree, outcome: outcome, duration: clock.now - start, progress: progress)
    }

    private func rootIsPresent(_ tree: FileTree) -> Bool {
        let descriptor = ggez_open_directory(rootPath)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var identity = ggez_identity()
        return ggez_identify(descriptor, &identity) == 0
            && FileSystemID(identity) == tree.fileSystem && identity.file_id == tree.fileID(FileTree.root)
    }

    // MARK: Workers

    private static let bufferSize = 256 * 1024
    /// Records are at least this long, which bounds how many fit in a buffer.
    private static let smallestRecord = 64

    private func work() {
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Self.bufferSize, alignment: 8)
        let entries = UnsafeMutablePointer<ggez_entry>.allocate(capacity: Self.bufferSize / Self.smallestRecord)
        defer {
            buffer.deallocate()
            entries.deallocate()
        }
        while let folder = nextFolder() {
            autoreleasepool {
                let listing = list(folder, buffer: buffer, entries: entries)
                finish(folder, listing)
            }
        }
    }

    private func nextFolder() -> Folder? {
        condition.lock()
        defer { condition.unlock() }
        while true {
            if cancelled.load(ordering: .relaxed) || state.withLock({ $0.tooLarge }) {
                condition.broadcast()
                return nil
            }
            let (folder, finished) = state.withLock { state -> (Folder?, Bool) in
                if let folder = state.queue.popLast() {
                    state.active += 1
                    state.inProgress.insert(folder.node)
                    return (folder, false)
                }
                return (nil, state.active == 0)
            }
            if let folder { return folder }
            if finished {
                condition.broadcast()
                return nil
            }
            condition.wait()
        }
    }

    private func list(
        _ folder: Folder, buffer: UnsafeMutableRawPointer, entries: UnsafeMutablePointer<ggez_entry>
    ) -> Listing {
        var listing = Listing()
        opening.begin(folder.node, path: folder.path)
        onOpen?(folder.path)
        let descriptor = ggez_open_directory(folder.path)
        let code = errno
        opening.end(folder.node)
        guard descriptor >= 0 else {
            listing.problem = switch code {
            case ENOENT: .vanished
            case EPERM: .isPrivate
            // Off limits because it belongs to the system or someone else is normal. Being locked
            // out of one's own folder isn't.
            case EACCES: Self.isOwnedByUser(folder.path) ? .unreadable : .noPermission
            default: .unreadable
            }
            return listing
        }
        defer { close(descriptor) }

        // The folder may have been swapped, or a drive mounted over it, since it was listed.
        var identity = ggez_identity()
        guard ggez_identify(descriptor, &identity) == 0 else {
            listing.problem = .unreadable
            return listing
        }
        let fileSystem = state.withLock { $0.tree.fileSystem }
        guard FileSystemID(identity) == fileSystem else {
            listing.problem = .otherVolume
            return listing
        }
        if let expected = folder.fileID, expected != identity.file_id {
            listing.problem = .unreadable
            return listing
        }

        while !cancelled.load(ordering: .relaxed) {
            let count = ggez_read_batch(descriptor, buffer, Self.bufferSize)
            if count == 0 { return listing }
            if count < 0 {
                if errno == ENOTSUP || errno == EINVAL, listing.batch.items.isEmpty {
                    listSlowly(descriptor, into: &listing)
                } else {
                    listing.problem = .unreadable
                }
                return listing
            }
            guard Int(count) <= Self.bufferSize / Self.smallestRecord,
                  ggez_decode_batch(buffer, Self.bufferSize, count, entries) == count
            else {
                listing.problem = .unreadable
                return listing
            }
            for index in 0 ..< Int(count) {
                add(entries[index], to: &listing)
            }
            // `finish` turns this into a "too large" result before anything overflows.
            if listing.batch.items.count > Self.maximumItems { return listing }
        }
        listing.problem = .unreadable // Cancelled part-way, so the listing isn't whole.
        return listing
    }

    private static func isOwnedByUser(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_uid == getuid()
    }

    private func listSlowly(_ descriptor: Int32, into listing: inout Listing) {
        struct Context {
            var listing: Listing
            let scanner: DiskScanner
        }
        var context = Context(listing: listing, scanner: self)
        let result = withUnsafeMutablePointer(to: &context) { pointer in
            ggez_read_fallback(descriptor, { entry, context in
                guard let entry, let raw = context else { return false }
                let context = raw.assumingMemoryBound(to: Context.self)
                add(entry.pointee, to: &context.pointee.listing)
                return !context.pointee.scanner.cancelled.load(ordering: .relaxed)
                    && context.pointee.listing.batch.items.count <= DiskScanner.maximumItems
            }, pointer)
        }
        listing = context.listing
        if result != 0 { listing.problem = .unreadable }
    }

    private func finish(_ folder: Folder, _ listing: Listing) {
        var listing = listing
        if folder.node == FileTree.root {
            for item in synthetic {
                listing.batch.add(.init(kind: .synthetic), name: Array(item.name.utf8))
            }
        }
        let batch = listing.batch
        let folders = batch.items.indices.filter {
            batch.items[$0].kind == .directory && !batch.items[$0].flags.contains(.mountPoint)
        }
        // Built before taking the lock, because making strings is the slow part.
        let prefix = folder.path == "/" ? "/" : folder.path + "/"
        let paths = folders.map { prefix + String(decoding: batch.name($0), as: UTF8.self) }
        var bytes: Int64 = 0
        var files = 0
        for item in batch.items where item.kind != .directory && item.kind != .synthetic {
            bytes += item.allocatedSize
            files += 1
        }
        let folderCount = batch.items.count { $0.kind == .directory }

        condition.lock()
        state.withLock { state in
            guard !state.isAbandoned else { return }
            state.active -= 1
            state.inProgress.remove(folder.node)
            state.progress.files += files
            state.progress.folders += folderCount
            state.progress.bytes += bytes
            state.progress.currentPath = folder.path
            switch listing.problem {
            case .unreadable, .isPrivate, .noPermission:
                if listing.problem == .isPrivate { state.tree.setFlag(.isPrivate, on: folder.node) }
                if listing.problem == .unreadable { state.tree.setFlag(.hasFailed, on: folder.node) }
                state.tree.setFlag(.unreadable, on: folder.node)
                state.progress.unreadable += 1
            case .otherVolume: state.tree.setFlag(.mountPoint, on: folder.node)
            case .vanished: state.tree.setFlag(.removed, on: folder.node)
            case nil: break
            }
            guard !batch.items.isEmpty else { return }
            if state.tree.count + batch.items.count > Self.maximumItems
                || !state.tree.canStore(names: batch.names.count)
            {
                state.tooLarge = true
                state.tree.setFlag(.unreadable, on: folder.node)
                return
            }
            let first = state.tree.appendChildren(batch, to: folder.node)
            state.tree.addToPreview(bytes, from: folder.anchor)
            guard !state.tooLarge else { return }
            let depth = folder.depth + 1
            for (index, path) in zip(folders, paths) {
                let node = first + NodeID(index)
                state.queue.append(Folder(
                    node: node, path: path, fileID: batch.items[index].fileID == 0 ? nil : batch.items[index].fileID,
                    anchor: depth <= Self.liveDepth ? node : folder.anchor, depth: depth
                ))
            }
        }
        condition.broadcast()
        condition.unlock()
    }
}

private struct Listing {
    var batch = FileTree.Batch()
    var problem: Problem?

    enum Problem {
        case unreadable, isPrivate, noPermission, vanished, otherVolume
    }
}

private let mayShareBlocks: UInt64 = 0x1 // EF_MAY_SHARE_BLOCKS
private let datalessFlag: UInt32 = 0x4000_0000 // SF_DATALESS

private func add(_ entry: ggez_entry, to listing: inout Listing) {
    guard let name = entry.name, entry.name_length > 0 else {
        listing.problem = .unreadable // An entry we can't even name: the folder isn't fully known.
        return
    }
    let rawName = UnsafeRawBufferPointer(start: name, count: Int(entry.name_length))
    var item = FileTree.NewItem(kind: .other)
    defer { listing.batch.add(item, name: rawName) }
    func has(_ value: Int) -> Bool {
        entry.valid & UInt32(value) != 0
    }
    if entry.error != 0 {
        listing.problem = .unreadable // The folder is listed, but not everything in it is known.
        return
    }
    switch entry.object_type {
    case VREG.rawValue: item.kind = .file
    case VDIR.rawValue: item.kind = .directory
    case VLNK.rawValue: item.kind = .symlink
    default: item.kind = .other
    }
    item.fileID = entry.file_id
    item.modified = UInt32(clamping: entry.modified)
    if entry.flags & datalessFlag != 0 { item.flags.insert(.dataless) }
    if item.kind == .directory {
        if has(GGEZ_HAS_MOUNTSTATUS), entry.mount_status != 0 { item.flags.insert(.mountPoint) }
    } else {
        if item.kind == .file, !has(GGEZ_HAS_LOGICAL), !has(GGEZ_HAS_ALLOC) { listing.problem = .unreadable }
        item.logicalSize = max(0, entry.logical_size)
        item.allocatedSize = max(0, has(GGEZ_HAS_ALLOC) ? entry.alloc_size : entry.logical_size)
        // Links can only be matched up by file ID.
        item.linkCount = has(GGEZ_HAS_LINKCOUNT) && entry.file_id != 0 ? entry.link_count : 1
        if has(GGEZ_HAS_PRIVATE) {
            item.flags.insert(.hasPrivateSize)
            item.privateSize = min(max(0, entry.private_size), item.allocatedSize)
        }
        if entry.ext_flags & mayShareBlocks != 0 { item.flags.insert(.mayShareBlocks) }
        if has(GGEZ_HAS_CLONEREFS), has(GGEZ_HAS_CLONEID), item.kind == .file {
            item.cloneCount = entry.clone_id == 0 ? 0 : entry.clone_refs
            item.cloneID = entry.clone_id
        }
    }
}

extension FileSystemID {
    init(_ identity: ggez_identity) {
        self.init(first: identity.fsid.0, second: identity.fsid.1)
    }
}
