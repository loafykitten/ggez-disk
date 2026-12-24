import Foundation

extension FileTree {
    /// Adds newly found bytes to a folder near the top and everything above it.
    mutating func addToPreview(_ bytes: Int64, from anchor: NodeID) {
        var current = anchor
        while true {
            totals[Int(current)] += bytes
            guard current != Self.root else { return }
            current = parents[Int(current)]
        }
    }

    /// A small copy with only the biggest items near the top. Folder totals stay true, so the
    /// difference between a folder and its listed children is "everything else".
    func summary(depth: Int, limit: Int) -> FileTree {
        var result = FileTree(rootPath: rootPath, fileSystem: fileSystem, rootFileID: fileIDs[0])
        result.totals[0] = totals[0]
        var level: [(source: NodeID, copy: NodeID)] = [(Self.root, Self.root)]
        for _ in 0 ..< depth {
            var next: [(NodeID, NodeID)] = []
            for (source, copy) in level {
                let largest = largestChildren(source, limit: limit)
                guard !largest.isEmpty else { continue }
                var batch = Batch()
                for node in largest {
                    batch.add(NewItem(kind: kinds[Int(node)], flags: flags[Int(node)]), name: nameBytes(node))
                }
                let first = result.appendChildren(batch, to: copy)
                for (offset, node) in largest.enumerated() {
                    let target = first + NodeID(offset)
                    result.totals[Int(target)] = totals[Int(node)]
                    if kinds[Int(node)] == .directory { next.append((node, target)) }
                }
            }
            level = next
        }
        return result
    }

    private func largestChildren(_ node: NodeID, limit: Int) -> [NodeID] {
        var biggest = BiggestItems(limit: limit)
        for child in childRange(node) where totals[Int(child)] > 0 && !flags[Int(child)].contains(.removed) {
            biggest.add(child, in: self)
        }
        return biggest.sorted(in: self)
    }
}
