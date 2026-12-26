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
        /// This node has an entry in `shared`, so `sharedStorage(_:)` only searches when set.
        static let hasSharedEntry = Flags(rawValue: 1 << 10)
        /// Compact storage bits for private size and clone ID, avoiding two 8-byte arrays per node.
        static let privateEqualsAlloc = Flags(rawValue: 1 << 11)
        static let privateIsZero = Flags(rawValue: 1 << 12)
        static let cloneEqualsFileID = Flags(rawValue: 1 << 13)
        static let hasCustomCloneID = Flags(rawValue: 1 << 14)

        static let storageBits: Flags = [
            .hasSharedEntry, .privateEqualsAlloc, .privateIsZero, .cloneEqualsFileID, .hasCustomCloneID,
        ]
    }

    public static let root: NodeID = 0

    /// The folder that was scanned, as an absolute path with no trailing slash (except "/").
    public let rootPath: String
    let rootPathUTF8: [UInt8]
    public internal(set) var fileSystem: FileSystemID

    /// Per-directory metadata, stored only for folders (~10% of nodes) instead of every file.
    struct DirInfo {
        var firstChild: UInt32 = 0
        var childCount: UInt32 = 0
        var itemCount: UInt32 = 0
        var ownModified: UInt32 = 0
    }

    // One element per item (41 bytes/node + 16 bytes/folder).
    var parents: ContiguousArray<UInt32> = []
    var nameOffsets: ContiguousArray<UInt32> = []
    var nameLengths: ContiguousArray<UInt16> = []
    var kinds: ContiguousArray<Kind> = []
    var flags: ContiguousArray<Flags> = []
    /// For directories: index into `dirs`. For all other items: `logicalSize` bit pattern.
    var logicalOrDir: ContiguousArray<UInt64> = []
    var fileIDs: ContiguousArray<UInt64> = []
    /// For folders: total allocated size inside. For ordinary files: own allocated size. For shared copies: 0.
    var totals: ContiguousArray<Int64> = []
    /// For folders: newest modification date inside (or own date if empty). For files: own modification date.
    var newest: ContiguousArray<UInt32> = []

    var dirs: ContiguousArray<DirInfo> = []
    var names: ContiguousArray<UInt8> = []

    /// Only for files whose private size is strictly between 0 and their allocated size.
    var partialPrivateSizes: [NodeID: Int64] = [:]
    /// Only for files whose clone ID is non-zero and differs from their file ID.
    var customCloneIDs: [NodeID: UInt64] = [:]

    /// Only for items with hardlinks or full clones. Always sorted by node.
    struct SharedStorage {
        var node: NodeID
        var linkCount: UInt32
        var cloneCount: UInt32
        var owner: NodeID = 0
        var allocatedSize: Int64 = 0
        var cloneID: UInt64 = 0
    }

    var shared: ContiguousArray<SharedStorage> = []

    init(rootPath: String, fileSystem: FileSystemID = .init(), rootFileID: UInt64 = 0) {
        self.rootPath = rootPath
        rootPathUTF8 = Array(rootPath.utf8)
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
        let index = Int(node)
        return kinds[index] == .directory ? 0 : Int64(bitPattern: logicalOrDir[index])
    }

    /// The item's own allocation, even when another entry is the one being counted.
    public func allocatedSize(_ node: NodeID) -> Int64 {
        let index = Int(node)
        if kinds[index] == .directory { return 0 }
        if flags[index].contains(.sharedCopy) {
            return sharedStorage(node)?.allocatedSize ?? 0
        }
        return totals[index]
    }

    func privateSize(of node: NodeID) -> Int64? {
        let index = Int(node)
        let flag = flags[index]
        guard flag.contains(.hasPrivateSize) else { return nil }
        if flag.contains(.privateIsZero) { return 0 }
        if flag.contains(.privateEqualsAlloc) { return allocatedSize(node) }
        return partialPrivateSizes[node] ?? 0
    }

    func cloneID(at index: Int) -> UInt64 {
        let flag = flags[index]
        if flag.contains(.cloneEqualsFileID) { return fileIDs[index] }
        if flag.contains(.hasCustomCloneID) {
            if flag.contains(.hasSharedEntry) {
                return sharedStorage(NodeID(index))?.cloneID ?? 0
            }
            return customCloneIDs[NodeID(index)] ?? 0
        }
        return 0
    }

    public func fileID(_ node: NodeID) -> UInt64 {
        fileIDs[Int(node)]
    }

    /// Number of items inside, not counting the item itself.
    public func itemCount(_ node: NodeID) -> Int {
        let index = Int(node)
        guard kinds[index] == .directory else { return 0 }
        return Int(dirs[Int(logicalOrDir[index])].itemCount)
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
        let index = Int(node)
        guard kinds[index] == .directory else { return 0 ..< 0 }
        let dir = dirs[Int(logicalOrDir[index])]
        return dir.firstChild ..< dir.firstChild + dir.childCount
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
            return sizeA != sizeB ? sizeA > sizeB : namePrecedes(a, b)
        }
    }

    func nameBytes(_ node: NodeID) -> ArraySlice<UInt8> {
        let start = Int(nameOffsets[Int(node)])
        return names[start ..< start + Int(nameLengths[Int(node)])]
    }

    /// Compares raw UTF-8 names of two nodes without copying.
    func namePrecedes(_ a: NodeID, _ b: NodeID) -> Bool {
        let startA = Int(nameOffsets[Int(a)]), lenA = Int(nameLengths[Int(a)])
        let startB = Int(nameOffsets[Int(b)]), lenB = Int(nameLengths[Int(b)])
        return names.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            let common = min(lenA, lenB)
            if common > 0 {
                let cmp = memcmp(base + startA, base + startB, common)
                if cmp != 0 { return cmp < 0 }
            }
            return lenA < lenB
        }
    }

    /// Checks whether a node's raw UTF-8 name equals `utf8` without allocating.
    func nameEquals(_ node: NodeID, _ utf8: UnsafeBufferPointer<UInt8>) -> Bool {
        let len = Int(nameLengths[Int(node)])
        guard len == utf8.count else { return false }
        if len == 0 { return true }
        let start = Int(nameOffsets[Int(node)])
        return names.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress, let other = utf8.baseAddress else { return false }
            return memcmp(base + start, other, len) == 0
        }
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

    /// Writes the NUL-terminated UTF-8 path of `node` into `buffer` without allocating a `String`.
    func writeCPath(of node: NodeID, into buffer: inout [UInt8], scratch: inout [NodeID]) {
        buffer.removeAll(keepingCapacity: true)
        if node == Self.root {
            buffer.append(contentsOf: rootPathUTF8)
            buffer.append(0)
            return
        }
        scratch.removeAll(keepingCapacity: true)
        var current = node
        while current != Self.root {
            scratch.append(current)
            current = parents[Int(current)]
        }
        if !(rootPathUTF8.count == 1 && rootPathUTF8[0] == UInt8(ascii: "/")) {
            buffer.append(contentsOf: rootPathUTF8)
        }
        names.withUnsafeBufferPointer { namesBuf in
            guard let base = namesBuf.baseAddress else { return }
            var i = scratch.count - 1
            while i >= 0 {
                let id = Int(scratch[i])
                buffer.append(UInt8(ascii: "/"))
                let start = Int(nameOffsets[id])
                let len = Int(nameLengths[id])
                if len > 0 {
                    buffer.append(contentsOf: UnsafeBufferPointer(start: base + start, count: len))
                }
                i -= 1
            }
        }
        buffer.append(0)
    }

    /// Finds an item by its path below the root.
    public func node(at path: String) -> NodeID? {
        if path == rootPath { return Self.root }
        let prefix = rootPath == "/" ? "/" : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        var current = Self.root
        for part in path.dropFirst(prefix.count).split(separator: "/") {
            let wanted = part.utf8
            var found: NodeID?
            for child in childRange(current) where !flags[Int(child)].contains(.removed) {
                if Int(nameLengths[Int(child)]) == wanted.count, nameBytes(child).elementsEqual(wanted) {
                    found = child
                    break
                }
            }
            guard let next = found else { return nil }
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
        for child in childRange(node) where !flags[Int(child)].contains(.removed) && totals[Int(child)] > 0 {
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
        guard flags[Int(node)].contains(.hasSharedEntry) else { return nil }
        var low = 0, high = shared.count
        while low < high {
            let middle = (low + high) / 2
            if shared[middle].node < node { low = middle + 1 } else { high = middle }
        }
        return low < shared.count && shared[low].node == node ? shared[low] : nil
    }

    /// For a shared copy, the entry whose size is being counted instead.
    public func countedCopy(of node: NodeID) -> NodeID? {
        guard flags(node).contains(.sharedCopy), let info = sharedStorage(node),
              info.owner != Self.root, !flags[Int(info.owner)].contains(.removed),
              !flags[Int(info.owner)].contains(.sharedCopy)
        else { return nil }
        return info.owner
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

        mutating func reset() {
            items.removeAll(keepingCapacity: items.capacity <= 2048)
            nameEnds.removeAll(keepingCapacity: nameEnds.capacity <= 2048)
            names.removeAll(keepingCapacity: names.capacity <= 65536)
        }

        func name(_ index: Int) -> ArraySlice<UInt8> {
            names[(index == 0 ? 0 : nameEnds[index - 1]) ..< nameEnds[index]]
        }
    }

    /// The name must already be at the end of `names`.
    private mutating func append(_ item: NewItem, nameOffset: UInt32, nameLength: Int, parent: NodeID) {
        let node = NodeID(kinds.count)
        let isShared = item.linkCount > 1 || item.cloneCount > 1
        var itemFlags = item.flags.subtracting(.storageBits)
        if isShared { itemFlags.insert(.hasSharedEntry) }
        if itemFlags.contains(.hasPrivateSize) {
            if item.privateSize == 0 {
                itemFlags.insert(.privateIsZero)
            } else if item.privateSize == item.allocatedSize {
                itemFlags.insert(.privateEqualsAlloc)
            } else {
                partialPrivateSizes[node] = item.privateSize
            }
        }
        if item.cloneID != 0 {
            if item.cloneID == item.fileID {
                itemFlags.insert(.cloneEqualsFileID)
            } else {
                itemFlags.insert(.hasCustomCloneID)
                if !isShared { customCloneIDs[node] = item.cloneID }
            }
        }

        parents.append(parent)
        nameOffsets.append(nameOffset)
        nameLengths.append(UInt16(nameLength))
        kinds.append(item.kind)
        flags.append(itemFlags)
        fileIDs.append(item.fileID)
        if item.kind == .directory {
            let dirIndex = UInt64(dirs.count)
            dirs.append(DirInfo(ownModified: item.modified))
            logicalOrDir.append(dirIndex)
            totals.append(0)
        } else {
            logicalOrDir.append(UInt64(bitPattern: item.logicalSize))
            totals.append(item.allocatedSize)
        }
        newest.append(item.modified)
        if isShared {
            shared.append(SharedStorage(
                node: node, linkCount: item.linkCount, cloneCount: item.cloneCount,
                allocatedSize: item.allocatedSize, cloneID: item.cloneID
            ))
        }
    }

    private mutating func append(_ item: NewItem, nameLength: Int, parent: NodeID) {
        append(item, nameOffset: UInt32(names.count - nameLength), nameLength: nameLength, parent: parent)
    }

    /// Adds all of a folder's children at once. Returns the ID of the first.
    @discardableResult
    mutating func appendChildren(_ batch: Batch, to folder: NodeID) -> NodeID {
        let first = NodeID(kinds.count)
        let addCount = batch.items.count
        let folderDir = Int(logicalOrDir[Int(folder)])
        dirs[folderDir].firstChild = first
        dirs[folderDir].childCount = UInt32(addCount)
        guard addCount > 0 else { return first }
        let baseNameOffset = names.count
        names.append(contentsOf: batch.names)
        var previousEnd = 0
        for index in 0 ..< addCount {
            let end = batch.nameEnds[index]
            append(
                batch.items[index], nameOffset: UInt32(baseNameOffset + previousEnd),
                nameLength: end - previousEnd, parent: folder
            )
            previousEnd = end
        }
        return first
    }

    mutating func setFlag(_ flag: Flags, on node: NodeID) {
        flags[Int(node)].insert(flag)
    }

    /// Sets the size of a synthetic item. Call `refresh()` afterwards.
    mutating func setSyntheticSize(_ size: Int64, of node: NodeID) {
        precondition(kinds[Int(node)] == .synthetic)
        totals[Int(node)] = max(0, size)
    }

    /// Updates a synthetic item and adjusts ancestor totals in O(depth), avoiding a full `refresh()`.
    mutating func updateSyntheticSize(_ size: Int64, of node: NodeID) {
        precondition(kinds[Int(node)] == .synthetic)
        let newSize = max(0, size)
        let oldSize = totals[Int(node)]
        totals[Int(node)] = newSize
        guard !flags[Int(node)].contains(.removed), node != Self.root else { return }
        let delta = newSize - oldSize
        guard delta != 0 else { return }
        var current = parents[Int(node)]
        while true {
            totals[Int(current)] += delta
            guard current != Self.root else { return }
            current = parents[Int(current)]
        }
    }

    func canStore(names more: Int) -> Bool {
        names.count + more < Int(UInt32.max)
    }

    enum ShareKey: Hashable {
        case clone(UInt64)
        case link(UInt64)
    }

    func shareKey(_ info: SharedStorage) -> ShareKey {
        // Hardlinks to a cloned file have its clone ID too, so clone groups cover both.
        info.cloneCount > 1 && info.cloneID != 0 ? .clone(info.cloneID) : .link(fileIDs[Int(info.node)])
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
