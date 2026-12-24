import Foundation

/// Index of an item in a `FileTree`. Stays valid when items are removed or folders are rescanned.
public typealias NodeID = UInt32

/// Every item found by a scan, stored in flat arrays so millions of files stay cheap.
///
/// The children of a folder are one contiguous block, and always come after the folder itself.
/// That lets `refresh()` compute all totals in a single backwards pass.
public struct FileTree: Sendable {
    public enum Kind: UInt8, Sendable {
        case directory, file, symlink, other
        /// Space that isn't a file the user can act on, such as macOS itself.
        case synthetic
    }

    public struct Flags: OptionSet, Sendable {
        public let rawValue: UInt16
        public init(rawValue: UInt16) {
            self.rawValue = rawValue
        }

        public static let removed = Flags(rawValue: 1 << 0)
        /// The folder itself couldn't be listed.
        public static let unreadable = Flags(rawValue: 1 << 1)
        /// Something inside this folder couldn't be read.
        public static let incomplete = Flags(rawValue: 1 << 2)
        /// Another drive is mounted here. It isn't included.
        public static let mountPoint = Flags(rawValue: 1 << 3)
        /// Shares its storage with another entry, which is the one being counted.
        public static let sharedCopy = Flags(rawValue: 1 << 4)
        /// Kept in iCloud, not downloaded.
        public static let dataless = Flags(rawValue: 1 << 5)
        public static let hasPrivateSize = Flags(rawValue: 1 << 6)
        public static let mayShareBlocks = Flags(rawValue: 1 << 7)
        /// Couldn't be listed because of macOS privacy protection, which Full Disk Access lifts for
        /// most folders. Others belong to the system or another account.
        public static let isPrivate = Flags(rawValue: 1 << 8)
        /// Couldn't be listed although it should have been: an error, or the user's own folder without
        /// permission to read it.
        public static let hasFailed = Flags(rawValue: 1 << 9)
    }

    public static let root: NodeID = 0

    /// The folder that was scanned, as an absolute path with no trailing slash (except "/").
    public let rootPath: String
    public internal(set) var fileSystem: FileSystemID

    // One element per item.
    var parents: ContiguousArray<UInt32> = []
    var firstChildren: ContiguousArray<UInt32> = []
    var childCounts: ContiguousArray<UInt32> = []
    var nameOffsets: ContiguousArray<UInt32> = []
    var nameLengths: ContiguousArray<UInt16> = []
    var kinds: ContiguousArray<Kind> = []
    var flags: ContiguousArray<Flags> = []
    var logicalSizes: ContiguousArray<Int64> = []
    var allocatedSizes: ContiguousArray<Int64> = []
    var privateSizes: ContiguousArray<Int64> = []
    var fileIDs: ContiguousArray<UInt64> = []
    var modified: ContiguousArray<UInt32> = []

    // Computed by `refresh()`. For folders these cover everything inside.
    var totals: ContiguousArray<Int64> = []
    var itemCounts: ContiguousArray<UInt32> = []
    var newest: ContiguousArray<UInt32> = []

    var names: ContiguousArray<UInt8> = []

    /// Which data each file holds. Kept for every file, because an ordinary one can gain a clone later.
    var cloneIDs: ContiguousArray<UInt64> = []

    /// Only for items with hardlinks or full clones. Always sorted by node.
    struct SharedStorage {
        var node: NodeID
        var linkCount: UInt32
        var cloneCount: UInt32
    }

    var shared: ContiguousArray<SharedStorage> = []

    init(rootPath: String, fileSystem: FileSystemID = .init(), rootFileID: UInt64 = 0) {
        self.rootPath = rootPath
        self.fileSystem = fileSystem
        let name = rootPath == "/" ? "/" : (rootPath as NSString).lastPathComponent
        names.append(contentsOf: name.utf8)
        append(NewItem(kind: .directory, fileID: rootFileID), nameLength: name.utf8.count, parent: 0)
    }

    // MARK: Reading

    /// Number of slots, including removed items. Valid IDs are `0..<count`.
    public var count: Int {
        kinds.count
    }

    public func kind(_ node: NodeID) -> Kind {
        kinds[Int(node)]
    }

    public func flags(_ node: NodeID) -> Flags {
        flags[Int(node)]
    }

    public func isDirectory(_ node: NodeID) -> Bool {
        kinds[Int(node)] == .directory
    }

    public func isRemoved(_ node: NodeID) -> Bool {
        flags[Int(node)].contains(.removed)
    }

    /// Size on disk. For a folder, everything inside it. Shared storage counts once per scan.
    public func size(_ node: NodeID) -> Int64 {
        totals[Int(node)]
    }

    public func logicalSize(_ node: NodeID) -> Int64 {
        logicalSizes[Int(node)]
    }

    /// The item's own allocation, even when another entry is the one being counted.
    public func allocatedSize(_ node: NodeID) -> Int64 {
        allocatedSizes[Int(node)]
    }

    public func fileID(_ node: NodeID) -> UInt64 {
        fileIDs[Int(node)]
    }

    /// Number of items inside, not counting the item itself.
    public func itemCount(_ node: NodeID) -> Int {
        Int(itemCounts[Int(node)])
    }

    /// When the item last changed. For a folder, the newest change of any file inside.
    public func lastModified(_ node: NodeID) -> Date? {
        let seconds = newest[Int(node)]
        return seconds == 0 ? nil : Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    func newestSeconds(_ node: NodeID) -> UInt32 {
        newest[Int(node)]
    }

    public func parent(_ node: NodeID) -> NodeID? {
        node == Self.root ? nil : parents[Int(node)]
    }

    /// The slots holding a folder's children, including removed ones.
    func childRange(_ node: NodeID) -> Range<NodeID> {
        let first = firstChildren[Int(node)]
        return first ..< first + childCounts[Int(node)]
    }

    public func children(_ node: NodeID) -> [NodeID] {
        childRange(node).filter { !flags[Int($0)].contains(.removed) }
    }

    /// Children, biggest first. Ties are ordered by name so the order never flickers.
    public func childrenBySize(_ node: NodeID) -> [NodeID] {
        sortedBySize(children(node))
    }

    public func sortedBySize(_ nodes: [NodeID]) -> [NodeID] {
        nodes.sorted { a, b in
            let sizeA = totals[Int(a)], sizeB = totals[Int(b)]
            return sizeA != sizeB ? sizeA > sizeB : nameBytes(a).lexicographicallyPrecedes(nameBytes(b))
        }
    }

    func nameBytes(_ node: NodeID) -> ArraySlice<UInt8> {
        let start = Int(nameOffsets[Int(node)])
        return ArraySlice(names[start ..< start + Int(nameLengths[Int(node)])])
    }

    /// The name as stored on disk.
    public func rawName(_ node: NodeID) -> String {
        let start = Int(nameOffsets[Int(node)])
        return String(decoding: names[start ..< start + Int(nameLengths[Int(node)])], as: UTF8.self)
    }

    /// The name as Finder shows it. A ":" on disk is a "/" to the user.
    public func name(_ node: NodeID) -> String {
        rawName(node).replacing(":", with: "/")
    }

    public func ancestors(_ node: NodeID) -> [NodeID] {
        var result: [NodeID] = []
        var current = node
        while let next = parent(current) {
            result.append(next)
            current = next
        }
        return result
    }

    public func isInside(_ node: NodeID, _ ancestor: NodeID) -> Bool {
        var current = node
        while current > ancestor, let next = parent(current) {
            current = next
        }
        return current == ancestor
    }

    public func path(_ node: NodeID) -> String {
        guard node != Self.root else { return rootPath }
        var parts = [rawName(node)]
        var current = parents[Int(node)]
        while current != Self.root {
            parts.append(rawName(current))
            current = parents[Int(current)]
        }
        return (rootPath == "/" ? "" : rootPath) + "/" + parts.reversed().joined(separator: "/")
    }

    /// Finds an item by its path below the root.
    public func node(at path: String) -> NodeID? {
        if path == rootPath { return Self.root }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        var current = Self.root
        for part in path.dropFirst(prefix.count).split(separator: "/") {
            let wanted = Array(part.utf8)
            guard let next = children(current).first(where: { nameBytes($0).elementsEqual(wanted) }) else { return nil }
            current = next
        }
        return current
    }

    /// Finds an item by its location in either spelling, as Finder shows it or on the Data volume.
    public func node(atFinderPath path: String, mapper: PathMapper = .system) -> NodeID? {
        let root = mapper.finderPath(rootPath), wanted = mapper.finderPath(path)
        if wanted == root { return Self.root }
        let prefix = root == "/" ? "/" : root + "/"
        guard wanted.hasPrefix(prefix) else { return nil }
        return node(at: (rootPath == "/" ? "" : rootPath) + "/" + wanted.dropFirst(prefix.count))
    }

    /// The biggest few children, without sorting all of them.
    public func biggestChildren(_ node: NodeID, limit: Int) -> [NodeID] {
        var biggest = BiggestItems(limit: limit)
        for child in children(node) where totals[Int(child)] > 0 {
            biggest.add(child, in: self)
        }
        return biggest.sorted(in: self)
    }

    /// Counts folders that couldn't be read, leaving out the ones macOS keeps at the top of every
    /// drive. `isPrivate` are those that Full Disk Access might open.
    public var unreadableCounts: (all: Int, isPrivate: Int, hasFailed: Int) {
        let ignored: Set = [
            ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems", ".Trashes", ".Trash",
        ]
        let folders = unreadableFolders.filter { !(parents[Int($0)] == Self.root && ignored.contains(rawName($0))) }
        return (
            folders.count, folders.count { flags[Int($0)].contains(.isPrivate) },
            folders.count { flags[Int($0)].contains(.hasFailed) }
        )
    }

    func sharedStorage(_ node: NodeID) -> SharedStorage? {
        var low = 0, high = shared.count
        while low < high {
            let middle = (low + high) / 2
            if shared[middle].node < node { low = middle + 1 } else { high = middle }
        }
        return low < shared.count && shared[low].node == node ? shared[low] : nil
    }

    /// For a shared copy, the entry whose size is being counted instead.
    public func countedCopy(of node: NodeID) -> NodeID? {
        guard flags(node).contains(.sharedCopy), let info = sharedStorage(node) else { return nil }
        let key = shareKey(info)
        return shared.first {
            !flags[Int($0.node)].contains(.removed) && !flags[Int($0.node)].contains(.sharedCopy) && shareKey($0) == key
        }?.node
    }

    /// Folders that couldn't be listed.
    public var unreadableFolders: [NodeID] {
        flags.indices.filter { flags[$0].contains(.unreadable) && !flags[$0].contains(.removed) }.map(NodeID.init)
    }

    // MARK: Building

    struct NewItem {
        var kind: Kind
        var flags: Flags = []
        var logicalSize: Int64 = 0
        var allocatedSize: Int64 = 0
        var privateSize: Int64 = 0
        var fileID: UInt64 = 0
        var modified: UInt32 = 0
        var linkCount: UInt32 = 1
        var cloneCount: UInt32 = 0
        var cloneID: UInt64 = 0
    }

    /// New items with their names packed end to end, so a folder costs a few allocations, not one per file.
    struct Batch {
        var items: [NewItem] = []
        var nameEnds: [Int] = []
        var names: [UInt8] = []

        mutating func add(_ item: NewItem, name: some Collection<UInt8>) {
            names.append(contentsOf: name.prefix(Int(UInt16.max)))
            nameEnds.append(names.count)
            items.append(item)
        }

        func name(_ index: Int) -> ArraySlice<UInt8> {
            names[(index == 0 ? 0 : nameEnds[index - 1]) ..< nameEnds[index]]
        }
    }

    /// The name must already be at the end of `names`.
    private mutating func append(_ item: NewItem, nameLength: Int, parent: NodeID) {
        let node = NodeID(kinds.count)
        parents.append(parent)
        firstChildren.append(0)
        childCounts.append(0)
        nameOffsets.append(UInt32(names.count - nameLength))
        nameLengths.append(UInt16(nameLength))
        kinds.append(item.kind)
        flags.append(item.flags)
        logicalSizes.append(item.logicalSize)
        allocatedSizes.append(item.allocatedSize)
        privateSizes.append(item.privateSize)
        fileIDs.append(item.fileID)
        modified.append(item.modified)
        cloneIDs.append(item.cloneID)
        totals.append(item.kind == .directory ? 0 : item.allocatedSize)
        itemCounts.append(0)
        newest.append(item.modified)
        if item.linkCount > 1 || item.cloneCount > 1 {
            shared.append(SharedStorage(
                node: node, linkCount: item.linkCount, cloneCount: item.cloneCount
            ))
        }
    }

    /// Adds all of a folder's children at once. Returns the ID of the first.
    @discardableResult
    mutating func appendChildren(_ batch: Batch, to folder: NodeID) -> NodeID {
        let first = NodeID(kinds.count)
        firstChildren[Int(folder)] = first
        childCounts[Int(folder)] = UInt32(batch.items.count)
        for (index, item) in batch.items.enumerated() {
            let name = batch.name(index)
            names.append(contentsOf: name)
            append(item, nameLength: name.count, parent: folder)
        }
        return first
    }

    mutating func setFlag(_ flag: Flags, on node: NodeID) {
        flags[Int(node)].insert(flag)
    }

    /// Sets the size of a synthetic item. Call `refresh()` afterwards.
    mutating func setSyntheticSize(_ size: Int64, of node: NodeID) {
        precondition(kinds[Int(node)] == .synthetic)
        allocatedSizes[Int(node)] = max(0, size)
    }

    // MARK: Changing

    /// Takes items out of the tree after they were trashed, moved away or deleted.
    ///
    /// `released` means the files are really gone. Files in the Trash still hold on to storage
    /// they share, so what the remaining copies would free doesn't change.
    public mutating func remove(_ nodes: some Sequence<NodeID>, released: Bool) {
        let nodes = withoutNested(nodes).filter { $0 != Self.root }
        let shares = released ? shares(of: nodes) : ReleasedShares()
        for node in nodes {
            flags[Int(node)].insert(.removed)
        }
        release(shares)
        refresh()
    }

    /// Hardlinks and clones that go away when files are deleted.
    public struct ReleasedShares: Sendable {
        var links: [UInt64: UInt32] = [:]
        var clones: [UInt64: UInt32] = [:]

        public init() {}

        public var isEmpty: Bool {
            links.isEmpty && clones.isEmpty
        }

        public mutating func merge(_ other: ReleasedShares) {
            links.merge(other.links, uniquingKeysWith: +)
            clones.merge(other.clones, uniquingKeysWith: +)
        }
    }

    /// What deleting these items takes away from copies elsewhere, in this scan or another.
    public func shares(of nodes: [NodeID]) -> ReleasedShares {
        var gone: [NodeID] = []
        for node in withoutNested(nodes) {
            forEachItem(in: node) { gone.append($0) }
        }
        var shares = ReleasedShares()
        for node in gone {
            if let info = sharedStorage(node), info.linkCount > 1 { shares.links[fileIDs[Int(node)], default: 0] += 1 }
        }
        var seen: Set<UInt64> = []
        for node in gone {
            guard let info = sharedStorage(node), info.cloneCount > 1, seen.insert(fileIDs[Int(node)]).inserted
            else { continue }
            // Clones are counted per file, so one goes only when its last link does.
            if info.linkCount <= shares.links[fileIDs[Int(node)]] ?? 1 {
                shares.clones[cloneIDs[Int(node)], default: 0] += 1
            }
        }
        return shares
    }

    /// Tells the remaining copies that others are gone. Returns whether that concerned any.
    @discardableResult
    public mutating func release(_ shares: ReleasedShares) -> Bool {
        guard !shares.isEmpty else { return false }
        var isChanged = false
        for index in shared.indices where !flags[Int(shared[index].node)].contains(.removed) {
            let node = Int(shared[index].node)
            if shared[index].linkCount > 1, let count = shares.links[fileIDs[node]] {
                shared[index].linkCount = max(1, shared[index].linkCount - min(count, shared[index].linkCount))
                isChanged = true
            }
            if shared[index].cloneCount > 1, let count = shares.clones[cloneIDs[node]] {
                shared[index].cloneCount = max(1, shared[index].cloneCount - min(count, shared[index].cloneCount))
                // Its private size has grown by an amount only a rescan can tell.
                if shared[index].cloneCount == 1 { flags[node].remove(.hasPrivateSize) }
                isChanged = true
            }
        }
        return isChanged
    }

    public enum GraftError: Error {
        /// The folder was removed, replaced, or isn't the one that was rescanned.
        case mismatch
        case tooLarge
    }

    /// Replaces the contents of `folder` with a newer scan of the same folder.
    public mutating func graft(_ subtree: FileTree, at folder: NodeID) throws(GraftError) {
        guard isDirectory(folder), !isRemoved(folder), subtree.rootPath == path(folder),
              subtree.fileSystem == fileSystem, subtree.fileIDs[0] == fileIDs[Int(folder)]
        else { throw .mismatch }
        guard subtree.count - 1 <= DiskScanner.maximumItems - count,
              canStore(names: subtree.names.count)
        else { throw .tooLarge }

        for child in childRange(folder) {
            flags[Int(child)].insert(.removed)
        }
        let offset = NodeID(kinds.count) - 1 // Subtree item 1 becomes the next free slot.
        let nameOffset = UInt32(names.count)
        let rest = 1 ..< subtree.count

        firstChildren[Int(folder)] = subtree.childCounts[0] == 0 ? 0 : subtree.firstChildren[0] + offset
        childCounts[Int(folder)] = subtree.childCounts[0]
        flags[Int(folder)] = subtree.flags[0]

        parents.append(contentsOf: subtree.parents[rest].map { $0 == 0 ? folder : $0 + offset })
        firstChildren.append(contentsOf: rest.map {
            subtree.childCounts[$0] == 0 ? 0 : subtree.firstChildren[$0] + offset
        })
        childCounts.append(contentsOf: subtree.childCounts[rest])
        nameOffsets.append(contentsOf: subtree.nameOffsets[rest].map { $0 + nameOffset })
        nameLengths.append(contentsOf: subtree.nameLengths[rest])
        names.append(contentsOf: subtree.names)
        kinds.append(contentsOf: subtree.kinds[rest])
        flags.append(contentsOf: subtree.flags[rest])
        logicalSizes.append(contentsOf: subtree.logicalSizes[rest])
        allocatedSizes.append(contentsOf: subtree.allocatedSizes[rest])
        privateSizes.append(contentsOf: subtree.privateSizes[rest])
        fileIDs.append(contentsOf: subtree.fileIDs[rest])
        modified.append(contentsOf: subtree.modified[rest])
        cloneIDs.append(contentsOf: subtree.cloneIDs[rest])
        totals.append(contentsOf: subtree.totals[rest])
        itemCounts.append(contentsOf: subtree.itemCounts[rest])
        newest.append(contentsOf: subtree.newest[rest])
        let newer = subtree.shared.map { info in
            SharedStorage(node: info.node + offset, linkCount: info.linkCount, cloneCount: info.cloneCount)
        }
        shared.append(contentsOf: newer)
        spreadRemoval()
        reconcileShares(with: newer)
        refresh()
    }

    /// Files outside a rescanned folder may have gained or lost copies inside it. The newer counts win.
    private mutating func reconcileShares(with newer: [SharedStorage]) {
        guard !newer.isEmpty else { return }
        var links: [UInt64: UInt32] = [:]
        var clones: [UInt64: UInt32] = [:]
        for info in newer {
            if info.linkCount > 1 { links[fileIDs[Int(info.node)]] = info.linkCount }
            if info.cloneCount > 1 { clones[cloneIDs[Int(info.node)]] = info.cloneCount }
        }
        let isNew = Set(newer.map(\.node))
        var known: [NodeID: SharedStorage] = [:]
        for info in shared {
            known[info.node] = info
        }
        for index in 0 ..< count where kinds[index] == .file && !flags[index].contains(.removed) {
            let node = NodeID(index)
            let linkCount = links[fileIDs[index]]
            let cloneCount = cloneIDs[index] == 0 ? nil : clones[cloneIDs[index]]
            guard linkCount != nil || cloneCount != nil, !isNew.contains(node) else { continue }
            var info = known[node] ?? SharedStorage(node: node, linkCount: 1, cloneCount: 0)
            if let linkCount { info.linkCount = linkCount }
            if let cloneCount {
                info.cloneCount = cloneCount
                privateSizes[index] = 0 // Fully shared now, so nothing is certain to come back.
            }
            known[node] = info
        }
        shared = ContiguousArray(known.values.sorted { $0.node < $1.node })
    }

    func canStore(names more: Int) -> Bool {
        names.count + more < Int(UInt32.max)
    }

    /// Parents come before children, so one forward pass spreads removal downwards.
    private mutating func spreadRemoval() {
        for index in 1 ..< max(1, count) where flags[Int(parents[index])].contains(.removed) {
            flags[index].insert(.removed)
        }
    }

    /// Recomputes everything derived: removed subtrees, owners of shared storage, and folder totals.
    mutating func refresh() {
        spreadRemoval()
        chooseOwners()
        for index in 0 ..< count {
            let own = kinds[index] == .directory || flags[index].contains(.sharedCopy) ? 0 : allocatedSizes[index]
            totals[index] = own
            itemCounts[index] = 0
            newest[index] = kinds[index] == .directory ? 0 : modified[index]
            if flags[index].contains(.unreadable) {
                flags[index].insert(.incomplete)
            } else {
                flags[index].remove(.incomplete)
            }
        }
        // Children come after parents, so one backward pass adds everything up.
        for index in stride(from: count - 1, to: 0, by: -1) where !flags[index].contains(.removed) {
            let parent = Int(parents[index])
            totals[parent] += totals[index]
            if kinds[index] != .synthetic {
                itemCounts[parent] += itemCounts[index] + 1
            }
            if newest[index] > newest[parent] { newest[parent] = newest[index] }
            if flags[index].contains(.incomplete) { flags[parent].insert(.incomplete) }
        }
        // An empty folder has nothing newer inside, so use its own date.
        for index in 0 ..< count where newest[index] == 0 {
            newest[index] = modified[index]
        }
    }

    enum ShareKey: Hashable {
        case clone(UInt64)
        case link(UInt64)
    }

    func shareKey(_ info: SharedStorage) -> ShareKey {
        // Hardlinks to a cloned file have its clone ID too, so clone groups cover both.
        info.cloneCount > 1 && cloneIDs[Int(info.node)] != 0
            ? .clone(cloneIDs[Int(info.node)]) : .link(fileIDs[Int(info.node)])
    }

    /// Picks which entry of each shared group is counted: the one with the smallest path, so that
    /// the answer doesn't depend on the order the scan happened to find them in.
    private mutating func chooseOwners() {
        var owners: [ShareKey: NodeID] = [:]
        owners.reserveCapacity(shared.count / 2)
        for info in shared where !flags[Int(info.node)].contains(.removed) {
            let key = shareKey(info)
            if let current = owners[key] {
                if pathPrecedes(info.node, current) { owners[key] = info.node }
            } else {
                owners[key] = info.node
            }
        }
        for info in shared where !flags[Int(info.node)].contains(.removed) {
            if owners[shareKey(info)] == info.node {
                flags[Int(info.node)].remove(.sharedCopy)
            } else {
                flags[Int(info.node)].insert(.sharedCopy)
            }
        }
    }

    private func pathPrecedes(_ a: NodeID, _ b: NodeID) -> Bool {
        // Climb to the level where the two paths split, then compare names there.
        var left = a, right = b
        var depthA = depth(a), depthB = depth(b)
        let shallowerFirst = depthA < depthB
        while depthA > depthB {
            left = parents[Int(left)]
            depthA -= 1
        }
        while depthB > depthA {
            right = parents[Int(right)]
            depthB -= 1
        }
        if left == right { return shallowerFirst }
        while parents[Int(left)] != parents[Int(right)] {
            left = parents[Int(left)]
            right = parents[Int(right)]
        }
        // A folder's name is followed by "/" in the full path, which sorts after characters like "-".
        let slash = [UInt8(ascii: "/")]
        return (nameBytes(left) + (left == a ? [] : slash))
            .lexicographicallyPrecedes(nameBytes(right) + (right == b ? [] : slash))
    }

    public func depth(_ node: NodeID) -> Int {
        var result = 0
        var current = node
        while current != Self.root {
            current = parents[Int(current)]
            result += 1
        }
        return result
    }
}

/// Identifies a mounted file system.
public struct FileSystemID: Hashable, Sendable, Codable {
    public var first: Int32 = 0
    public var second: Int32 = 0

    public init(first: Int32 = 0, second: Int32 = 0) {
        self.first = first
        self.second = second
    }
}
