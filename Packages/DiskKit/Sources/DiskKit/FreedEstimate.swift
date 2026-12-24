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
    /// Shared data counted as staying in use because not all of its copies are in this tree's
    /// selection. When copies are selected in another scan of the same drive, it may come back.
    public var heldElsewhere: Int64 = 0

    public init() {}

    /// One number is honest when both ends are within 1% (or 64 KB) of each other.
    public var isPrecise: Bool {
        !isApproximate && atMost - atLeast <= max(atMost / 100, 64000)
    }
}

public extension FileTree {
    /// Drops items that are inside another item in the list, and duplicates.
    func withoutNested(_ nodes: some Sequence<NodeID>) -> [NodeID] {
        let chosen = Set(nodes)
        return chosen.filter { node in !ancestors(node).contains(where: chosen.contains) }.sorted()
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
        var result = FreedEstimate()
        var links: [UInt64: (node: NodeID, found: UInt32, total: UInt32)] = [:]
        var clones: [UInt64: (found: UInt32, total: UInt32, largest: Int64, privateSize: Int64)] = [:]

        /// Counts a file whose links are all known to be selected.
        func count(_ node: NodeID) {
            let index = Int(node)
            let allocated = allocatedSizes[index]
            let known = flags[index].contains(.hasPrivateSize)
            if !known, allocated > 0 { result.isApproximate = true }
            let least = known ? privateSizes[index] : 0
            if let info = sharedStorage(node), info.cloneCount > 1, cloneIDs[index] != 0 {
                var family = clones[cloneIDs[index]] ?? (0, info.cloneCount, 0, 0)
                family.found += 1
                family.largest = max(family.largest, allocated)
                family.privateSize += least
                clones[cloneIDs[index]] = family
                result.sharesStorage = true
                return
            }
            if flags[index].contains(.mayShareBlocks), least < allocated { result.sharesStorage = true }
            result.atLeast += least
            result.atMost += allocated
        }

        for node in withoutNested(nodes) {
            result.shownSize += size(node)
            forEachItem(in: node) { item in
                let index = Int(item)
                result.itemCount += 1
                if flags[index].contains(.unreadable) { result.hasUnreadable = true }
                guard kinds[index] != .directory, kinds[index] != .synthetic else { return }
                if let info = sharedStorage(item), info.linkCount > 1 {
                    links[fileIDs[index], default: (item, 0, info.linkCount)].found += 1
                } else {
                    count(item)
                }
            }
        }
        for link in links.values {
            if link.found >= link.total {
                count(link.node)
            } else if allocatedSizes[Int(link.node)] > 0 {
                result.hasOutsideLinks = true
                result.heldElsewhere += allocatedSizes[Int(link.node)]
            }
        }
        for family in clones.values {
            result.atLeast += family.privateSize
            // With the whole family selected the shared blocks may come back once, unless a
            // modified clone somewhere still uses them. macOS doesn't tell us which.
            if family.found < family.total { result.heldElsewhere += max(0, family.largest - family.privateSize) }
            result.atMost += family.found >= family.total ? max(family.largest, family.privateSize) : family.privateSize
        }
        return result
    }
}
