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
                allocatedSizes.withUnsafeBufferPointer { allocBuf in
                    modified.withUnsafeBufferPointer { modBuf in
                        flags.withUnsafeMutableBufferPointer { flagsBuf in
                            totals.withUnsafeMutableBufferPointer { totalsBuf in
                                itemCounts.withUnsafeMutableBufferPointer { countsBuf in
                                    newest.withUnsafeMutableBufferPointer { newestBuf in
                                        for index in 0 ..< n {
                                            let kind = kindsBuf[index]
                                            let flag = flagsBuf[index]
                                            totalsBuf[index] = kind == .directory || flag.contains(.sharedCopy)
                                                ? 0 : allocBuf[index]
                                            countsBuf[index] = 0
                                            newestBuf[index] = kind == .directory ? 0 : modBuf[index]
                                            if flag.contains(.unreadable) {
                                                flagsBuf[index].insert(.incomplete)
                                            } else {
                                                flagsBuf[index].remove(.incomplete)
                                            }
                                        }
                                        // Children come after parents, so one backward pass adds everything up.
                                        var index = n - 1
                                        while index > 0 {
                                            let time = newestBuf[index]
                                            let flag = flagsBuf[index]
                                            if !flag.contains(.removed) {
                                                let parent = Int(parentsBuf[index])
                                                totalsBuf[parent] += totalsBuf[index]
                                                if kindsBuf[index] != .synthetic {
                                                    countsBuf[parent] += countsBuf[index] + 1
                                                }
                                                if time > newestBuf[parent] { newestBuf[parent] = time }
                                                if flag.contains(.incomplete) { flagsBuf[parent].insert(.incomplete) }
                                            }
                                            // An empty folder has nothing newer inside, so use its own date.
                                            if time == 0 { newestBuf[index] = modBuf[index] }
                                            index -= 1
                                        }
                                        if newestBuf[0] == 0 { newestBuf[0] = modBuf[0] }
                                    }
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
        for index in shared.indices where !flags[Int(shared[index].node)].contains(.removed) {
            let node = shared[index].node
            let owner = owners[shareKey(shared[index])] ?? node
            shared[index].owner = owner
            if owner == node {
                flags[Int(node)].remove(.sharedCopy)
            } else {
                flags[Int(node)].insert(.sharedCopy)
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
        let startL = Int(nameOffsets[Int(left)]), lenL = Int(nameLengths[Int(left)])
        let startR = Int(nameOffsets[Int(right)]), lenR = Int(nameLengths[Int(right)])
        let hasSlashL = left != a
        let hasSlashR = right != b
        return names.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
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
}
