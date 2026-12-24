import Foundation

/// How much space removing something would give back.
///
/// A range, because files can share storage with copies elsewhere, and macOS only says how
/// much of each file is private to it.
public struct FreedEstimate: Sendable, Equatable {
    public var atLeast: Int64 = 0
    public var atMost: Int64 = 0
    /// Files and folders, including everything inside.
    public var itemCount = 0
    /// Size on disk as shown in the lists.
    public var shownSize: Int64 = 0
    public var hasOutsideLinks = false
    public var sharesStorage = false
    /// Some private sizes are unknown. They count as 0 in `atLeast`, so show "about `atMost`" instead.
    public var isApproximate = false
    public var hasUnreadable = false

    public init() {}

    /// One number is honest when both ends are within 1% (or 64 KB) of each other.
    public var isPrecise: Bool {
        !isApproximate && atMost - atLeast <= max(atMost / 100, 64000)
    }

    /// Items chosen in one scan.
    public struct Selection: Sendable {
        public var tree: FileTree
        public var nodes: [NodeID]

        public init(tree: FileTree, nodes: [NodeID]) {
            self.tree = tree
            self.nodes = nodes
        }
    }

    /// The estimate for everything together. Copies of the same data chosen in different scans of
    /// one drive are recognised as such.
    public init(removing selections: [Selection]) {
        var counter = FreedCounter()
        for selection in selections {
            counter.add(selection)
        }
        self = counter.finish()
    }
}

private struct FreedCounter {
    private struct Key: Hashable {
        var drive: FileSystemID
        var id: UInt64
    }

    private struct File {
        var allocated: Int64
        /// Nil when the file system doesn't say.
        var privateSize: Int64?
        var mayShare: Bool
        var cloneID: UInt64
        var cloneCount: UInt32
    }

    private var result = FreedEstimate()
    private var links: [Key: (file: File, found: UInt32, total: UInt32)] = [:]
    private var clones: [Key: (found: UInt32, total: UInt32, largest: Int64, privateSize: Int64)] = [:]

    mutating func add(_ selection: FreedEstimate.Selection) {
        let tree = selection.tree
        for node in tree.withoutNested(selection.nodes) {
            result.shownSize += tree.size(node)
            tree.forEachItem(in: node) { item in
                let index = Int(item)
                result.itemCount += 1
                if tree.flags[index].contains(.unreadable) { result.hasUnreadable = true }
                guard tree.kinds[index] != .directory, tree.kinds[index] != .synthetic else { return }
                let info = tree.sharedStorage(item)
                let file = File(
                    allocated: tree.allocatedSizes[index],
                    privateSize: tree.flags[index].contains(.hasPrivateSize) ? tree.privateSizes[index] : nil,
                    mayShare: tree.flags[index].contains(.mayShareBlocks),
                    cloneID: tree.cloneIDs[index], cloneCount: info?.cloneCount ?? 0
                )
                guard let info, info.linkCount > 1 else { return count(file, on: tree.fileSystem) }
                let key = Key(drive: tree.fileSystem, id: tree.fileIDs[index])
                var link = links[key] ?? (file, 0, 0)
                link.found += 1
                link.total = max(link.total, info.linkCount) // The more recent scan may know of more.
                links[key] = link
            }
        }
    }

    /// Counts a file that would really go, with all of its links.
    private mutating func count(_ file: File, on drive: FileSystemID) {
        if file.privateSize == nil, file.allocated > 0 { result.isApproximate = true }
        let least = file.privateSize ?? 0
        if file.cloneCount > 1, file.cloneID != 0 {
            let key = Key(drive: drive, id: file.cloneID)
            var family = clones[key] ?? (0, 0, 0, 0)
            family.found += 1
            family.total = max(family.total, file.cloneCount)
            family.largest = max(family.largest, file.allocated)
            family.privateSize += least
            clones[key] = family
            result.sharesStorage = true
            return
        }
        if file.mayShare, least < file.allocated { result.sharesStorage = true }
        result.atLeast += least
        result.atMost += file.allocated
    }

    mutating func finish() -> FreedEstimate {
        for (key, link) in links {
            if link.found >= link.total {
                count(link.file, on: key.drive)
            } else if link.file.allocated > 0 {
                result.hasOutsideLinks = true
            }
        }
        for family in clones.values {
            result.atLeast += family.privateSize
            // With the whole family selected the shared blocks may come back once, unless a
            // modified clone somewhere still uses them. macOS doesn't tell us which.
            result.atMost += family.found >= family.total ? max(family.largest, family.privateSize) : family.privateSize
        }
        return result
    }
}

public extension FileTree {
    /// Drops items that are inside another item in the list, and duplicates.
    func withoutNested(_ nodes: some Sequence<NodeID>) -> [NodeID] {
        let chosen = Set(nodes)
        return chosen.filter { !hasAncestor(of: $0, in: chosen) }.sorted()
    }

    func hasAncestor(of node: NodeID, in set: Set<NodeID>) -> Bool {
        guard !set.isEmpty else { return false }
        var current = node
        while current != Self.root {
            let parent = parents[Int(current)]
            if set.contains(parent) { return true }
            current = parent
        }
        return false
    }

    /// Calls `body` for the item and everything inside it, skipping removed items.
    func forEachItem(in node: NodeID, _ body: (NodeID) -> Void) {
        var stack = [node]
        while let next = stack.popLast() {
            if flags[Int(next)].contains(.removed) { continue }
            body(next)
            stack.append(contentsOf: childRange(next))
        }
    }

    func estimateFreed(removing nodes: some Sequence<NodeID>) -> FreedEstimate {
        FreedEstimate(removing: [.init(tree: self, nodes: Array(nodes))])
    }
}
