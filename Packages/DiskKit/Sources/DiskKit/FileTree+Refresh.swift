import Foundation

extension FileTree {
    /// Parents come before children, so one forward pass spreads removal downwards.
    mutating func spreadRemoval() {
        let n = count
        guard n > 1 else { return }
        parents.withUnsafeBufferPointer { parentsBuf in
            flags.withUnsafeMutableBufferPointer { flagsBuf in
                for index in 1 ..< n where flagsBuf[Int(parentsBuf[index])].contains(.removed) {
                    flagsBuf[index].insert(.removed)
                }
            }
        }
    }

    /// Recomputes everything derived: removed subtrees, owners of shared storage, and folder totals.
    mutating func refresh() {
        spreadRemoval()
        chooseOwners()
        let n = count
        guard n > 0 else { return }
        parents.withUnsafeBufferPointer { parentsBuf in
            kinds.withUnsafeBufferPointer { kindsBuf in
                logicalOrDir.withUnsafeBufferPointer { logicalOrDirBuf in
                    flags.withUnsafeMutableBufferPointer { flagsBuf in
                        totals.withUnsafeMutableBufferPointer { totalsBuf in
                            dirs.withUnsafeMutableBufferPointer { dirsBuf in
                                newest.withUnsafeMutableBufferPointer { newestBuf in
                                    for index in 0 ..< n {
                                        let kind = kindsBuf[index]
                                        if kind == .directory {
                                            totalsBuf[index] = 0
                                            dirsBuf[Int(logicalOrDirBuf[index])].itemCount = 0
                                            newestBuf[index] = 0
                                        }
                                        let flag = flagsBuf[index]
                                        if flag.contains(.unreadable) {
                                            flagsBuf[index].insert(.incomplete)
                                        } else if flag.contains(.incomplete) {
                                            flagsBuf[index].remove(.incomplete)
                                        }
                                    }
                                    // Children come after parents, so one backward pass adds everything up.
                                    var index = n - 1
                                    while index > 0 {
                                        let time = newestBuf[index]
                                        let flag = flagsBuf[index]
                                        let kind = kindsBuf[index]
                                        if !flag.contains(.removed) {
                                            let parent = Int(parentsBuf[index])
                                            totalsBuf[parent] += totalsBuf[index]
                                            if kind != .synthetic {
                                                let parentDir = Int(logicalOrDirBuf[parent])
                                                let inside = kind == .directory
                                                    ? dirsBuf[Int(logicalOrDirBuf[index])].itemCount : 0
                                                dirsBuf[parentDir].itemCount += inside + 1
                                            }
                                            if time > newestBuf[parent] { newestBuf[parent] = time }
                                            if flag.contains(.incomplete) { flagsBuf[parent].insert(.incomplete) }
                                        }
                                        // An empty folder has nothing newer inside, so use its own date.
                                        if kind == .directory, time == 0 {
                                            newestBuf[index] = dirsBuf[Int(logicalOrDirBuf[index])].ownModified
                                        }
                                        index -= 1
                                    }
                                    if newestBuf[0] == 0 { newestBuf[0] = dirsBuf[0].ownModified }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Picks which entry of each shared group is counted: the one with the smallest path, so that
    /// the answer doesn't depend on the order the scan happened to find them in.
    private mutating func chooseOwners() {
        guard !shared.isEmpty else { return }
        struct Group {
            var owner: NodeID
            var head: Int32
        }
        var groups: [ShareKey: Group] = [:]
        groups.reserveCapacity(shared.count / 2)
        var nextInGroup = [Int32](repeating: -1, count: shared.count)

        parents.withUnsafeBufferPointer { parentsBuf in
            nameOffsets.withUnsafeBufferPointer { offsetsBuf in
                nameLengths.withUnsafeBufferPointer { lengthsBuf in
                    names.withUnsafeBufferPointer { namesBuf in
                        for index in shared.indices {
                            let info = shared[index]
                            let nodeIdx = Int(info.node)
                            if flags[nodeIdx].contains(.removed) {
                                totals[nodeIdx] = flags[nodeIdx].contains(.sharedCopy) ? 0 : info.allocatedSize
                                continue
                            }
                            let key = shareKey(info)
                            if var group = groups[key] {
                                if Self.pathPrecedes(
                                    info.node, group.owner, parents: parentsBuf,
                                    offsets: offsetsBuf, lengths: lengthsBuf, names: namesBuf
                                ) {
                                    group.owner = info.node
                                }
                                nextInGroup[index] = group.head
                                group.head = Int32(index)
                                groups[key] = group
                            } else {
                                groups[key] = Group(owner: info.node, head: Int32(index))
                            }
                        }
                    }
                }
            }
        }

        for group in groups.values {
            let owner = group.owner
            var idx = Int(group.head)
            while idx >= 0 {
                let node = shared[idx].node
                let nodeIdx = Int(node)
                shared[idx].owner = owner
                if owner == node {
                    flags[nodeIdx].remove(.sharedCopy)
                    totals[nodeIdx] = shared[idx].allocatedSize
                } else {
                    flags[nodeIdx].insert(.sharedCopy)
                    totals[nodeIdx] = 0
                }
                idx = Int(nextInGroup[idx])
            }
        }
    }

    private static func pathPrecedes(
        _ a: NodeID, _ b: NodeID,
        parents: UnsafeBufferPointer<UInt32>,
        offsets: UnsafeBufferPointer<UInt32>,
        lengths: UnsafeBufferPointer<UInt16>,
        names: UnsafeBufferPointer<UInt8>
    ) -> Bool {
        // Climb to the level where the two paths split, then compare names there.
        var left = a, right = b
        var depthA = 0
        var c = a
        while c != Self.root {
            c = parents[Int(c)]
            depthA += 1
        }
        var depthB = 0
        c = b
        while c != Self.root {
            c = parents[Int(c)]
            depthB += 1
        }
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
        let startL = Int(offsets[Int(left)]), lenL = Int(lengths[Int(left)])
        let startR = Int(offsets[Int(right)]), lenR = Int(lengths[Int(right)])
        let hasSlashL = left != a
        let hasSlashR = right != b
        guard let base = names.baseAddress else { return false }
        let common = min(lenL, lenR)
        if common > 0 {
            let cmp = memcmp(base + startL, base + startR, common)
            if cmp != 0 { return cmp < 0 }
        }
        let slash = UInt8(ascii: "/")
        if lenL == lenR {
            return !hasSlashL && hasSlashR
        } else if lenL < lenR {
            if !hasSlashL { return true }
            let nextR = base[startR + lenL]
            if slash != nextR { return slash < nextR }
            return lenL + 1 < lenR + (hasSlashR ? 1 : 0)
        } else {
            if !hasSlashR { return false }
            let nextL = base[startL + lenR]
            if nextL != slash { return nextL < slash }
            return lenL + (hasSlashL ? 1 : 0) < lenR + 1
        }
    }
}
