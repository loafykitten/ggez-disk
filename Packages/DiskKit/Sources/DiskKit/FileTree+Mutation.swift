import Foundation

public extension FileTree {
    // MARK: Changing

    /// Takes items out of the tree after they were trashed, moved away or deleted.
    ///
    /// `released` means the files are really gone. Files in the Trash still hold on to storage
    /// they share, so what the remaining copies would free doesn't change.
    mutating func remove(_ nodes: some Sequence<NodeID>, released: Bool) {
        let nodes = withoutNested(nodes).filter { $0 != Self.root }
        let shares = released ? shares(of: nodes) : ReleasedShares()
        for node in nodes {
            flags[Int(node)].insert(.removed)
        }
        release(shares)
        refresh()
    }

    /// Hardlinks and clones that go away when files are deleted.
    struct ReleasedShares: Sendable {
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
    func shares(of nodes: [NodeID]) -> ReleasedShares {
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
                shares.clones[info.cloneID, default: 0] += 1
            }
        }
        return shares
    }

    /// Tells the remaining copies that others are gone. Returns whether that concerned any.
    @discardableResult
    mutating func release(_ shares: ReleasedShares) -> Bool {
        guard !shares.isEmpty else { return false }
        var isChanged = false
        for index in shared.indices where !flags[Int(shared[index].node)].contains(.removed) {
            let node = Int(shared[index].node)
            if shared[index].linkCount > 1, let count = shares.links[fileIDs[node]] {
                shared[index].linkCount = max(1, shared[index].linkCount - min(count, shared[index].linkCount))
                isChanged = true
            }
            if shared[index].cloneCount > 1, let count = shares.clones[shared[index].cloneID] {
                shared[index].cloneCount = max(1, shared[index].cloneCount - min(count, shared[index].cloneCount))
                // Its private size has grown by an amount only a rescan can tell.
                if shared[index].cloneCount == 1 { flags[node].remove(.hasPrivateSize) }
                isChanged = true
            }
        }
        return isChanged
    }

    enum GraftError: Error {
        /// The folder was removed, replaced, or isn't the one that was rescanned.
        case mismatch
        case tooLarge
    }

    /// Replaces the contents of `folder` with a newer scan of the same folder.
    mutating func graft(_ subtree: FileTree, at folder: NodeID) throws(GraftError) {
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
        let dirOffset = UInt64(dirs.count) - 1 // Subtree dir 1 becomes the next free dir slot.
        let rest = 1 ..< subtree.count

        let folderDir = Int(logicalOrDir[Int(folder)])
        let subRootDir = subtree.dirs[0]
        dirs[folderDir].firstChild = subRootDir.childCount == 0 ? 0 : subRootDir.firstChild + offset
        dirs[folderDir].childCount = subRootDir.childCount
        dirs[folderDir].ownModified = subRootDir.ownModified
        flags[Int(folder)] = subtree.flags[0]

        dirs.append(contentsOf: subtree.dirs.dropFirst().map { dir in
            DirInfo(
                firstChild: dir.childCount == 0 ? 0 : dir.firstChild + offset,
                childCount: dir.childCount,
                itemCount: dir.itemCount,
                ownModified: dir.ownModified
            )
        })
        parents.append(contentsOf: subtree.parents[rest].map { $0 == 0 ? folder : $0 + offset })
        nameOffsets.append(contentsOf: subtree.nameOffsets[rest].map { $0 + nameOffset })
        nameLengths.append(contentsOf: subtree.nameLengths[rest])
        names.append(contentsOf: subtree.names)
        kinds.append(contentsOf: subtree.kinds[rest])
        flags.append(contentsOf: subtree.flags[rest])
        logicalOrDir.append(contentsOf: rest.map { index in
            subtree.kinds[index] == .directory ? subtree.logicalOrDir[index] + dirOffset : subtree.logicalOrDir[index]
        })
        fileIDs.append(contentsOf: subtree.fileIDs[rest])
        totals.append(contentsOf: subtree.totals[rest])
        newest.append(contentsOf: subtree.newest[rest])
        for (node, size) in subtree.partialPrivateSizes where node > 0 {
            partialPrivateSizes[node + offset] = size
        }
        for (node, cid) in subtree.customCloneIDs where node > 0 {
            customCloneIDs[node + offset] = cid
        }
        let newer = subtree.shared.map { info in
            SharedStorage(
                node: info.node + offset, linkCount: info.linkCount, cloneCount: info.cloneCount,
                allocatedSize: info.allocatedSize, cloneID: info.cloneID
            )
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
            if info.cloneCount > 1 { clones[info.cloneID] = info.cloneCount }
        }
        let isNew = Set(newer.map(\.node))
        var known: [NodeID: SharedStorage] = [:]
        for info in shared {
            known[info.node] = info
        }
        for index in 0 ..< count where kinds[index] == .file && !flags[index].contains(.removed) {
            let node = NodeID(index)
            let linkCount = links[fileIDs[index]]
            let cid = cloneID(at: index)
            let cloneCount = cid == 0 ? nil : clones[cid]
            guard linkCount != nil || cloneCount != nil, !isNew.contains(node) else { continue }
            var info = known[node] ?? SharedStorage(
                node: node, linkCount: 1, cloneCount: 0, allocatedSize: totals[index], cloneID: cid
            )
            if let linkCount { info.linkCount = linkCount }
            if let cloneCount {
                info.cloneCount = cloneCount
                // Fully shared now, so nothing is certain to come back.
                flags[index].remove(.privateEqualsAlloc)
                flags[index].insert(.privateIsZero)
                partialPrivateSizes.removeValue(forKey: node)
            }
            if flags[index].contains(.hasCustomCloneID) {
                customCloneIDs.removeValue(forKey: node)
            }
            flags[index].insert(.hasSharedEntry)
            known[node] = info
        }
        shared = ContiguousArray(known.values.sorted { $0.node < $1.node })
    }
}
