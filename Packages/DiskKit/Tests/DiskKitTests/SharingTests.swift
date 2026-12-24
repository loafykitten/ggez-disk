@testable import DiskKit
import Testing

/// Hardlinks and clones when only part of the tree changes.
struct SharingTests {
    @Test func deletingALinkInOneScanUpdatesAnother() {
        func scan(_ path: String) -> FileTree {
            var tree = FileTree(rootPath: path)
            tree.appendChildren([item("movie", 100, id: 7, links: 2)], to: 0)
            tree.refresh()
            return tree
        }
        let a = scan("/a")
        var b = scan("/b")
        #expect(b.estimateFreed(removing: [1]).atMost == 0)
        let isChanged = b.release(a.shares(of: [1]))
        #expect(isChanged)
        #expect(b.estimateFreed(removing: [1]).atLeast == 100)
    }

    @Test func copiesChosenInDifferentScansAreRecognised() {
        func scan(_ path: String, links: UInt32, id: UInt64 = 7) -> FileTree {
            var tree = FileTree(rootPath: path, fileSystem: .init(first: 1))
            tree.appendChildren([item("file", 100, id: id, links: links), item("other", 1, id: 8)], to: 0)
            tree.refresh()
            return tree
        }
        let a = scan("/a", links: 2), b = scan("/b", links: 2)
        let both = FreedEstimate(removing: [.init(tree: a, nodes: [1]), .init(tree: b, nodes: [1])])
        #expect(both.atLeast == 100 && both.atMost == 100 && !both.hasOutsideLinks)
        // One link and an unrelated file: the other link still holds the data.
        let one = FreedEstimate(removing: [.init(tree: a, nodes: [1]), .init(tree: b, nodes: [2])])
        #expect(one.atMost == 1 && one.hasOutsideLinks)
        // The same ID on another drive is another file.
        var elsewhere = b
        elsewhere.fileSystem = .init(first: 2)
        let split = FreedEstimate(removing: [.init(tree: a, nodes: [1]), .init(tree: elsewhere, nodes: [1])])
        #expect(split.atMost == 0)
    }

    private func linkedTree() -> FileTree {
        FileTreeTests.linkedTree()
    }

    private func clonePair() -> FileTree {
        var tree = FileTree(rootPath: "/r")
        tree.appendChildren([
            item("a", 100, id: 1, clones: 2, cloneID: 9, privateSize: 0),
            item("b", 100, id: 2, clones: 2, cloneID: 9, privateSize: 0),
        ], to: 0)
        tree.refresh()
        return tree
    }

    @Test func `graft refuses the wrong folder`() {
        var tree = linkedTree()
        let folder = tree.find("C")
        for wrong in [
            FileTree(rootPath: "/r/B", rootFileID: 3), // Another path.
            FileTree(rootPath: "/r/C", rootFileID: 99), // Replaced since.
            FileTree(rootPath: "/r/C", fileSystem: .init(first: 1), rootFileID: 3), // Another drive.
        ] {
            #expect(throws: FileTree.GraftError.self) { try tree.graft(wrong, at: folder) }
        }
        tree.remove([folder], released: true)
        let late = FileTree(rootPath: "/r/C", rootFileID: 3)
        #expect(throws: FileTree.GraftError.self) { try tree.graft(late, at: folder) }
        #expect(tree.isRemoved(folder))
    }

    @Test func `rescan finding A new link updates the old ones`() throws {
        var tree = linkedTree()
        // A third link to file 7, and a first link to the ordinary C/own, both appear in B.
        var newer = FileTree(rootPath: "/r/B", rootFileID: 0)
        newer.appendChildren([item("file", 10, id: 7, links: 3), item("own2", 5, id: 8, links: 2)], to: 0)
        newer.refresh()
        try tree.graft(newer, at: tree.find("B"))
        #expect(tree.size(0) == 15) // Still 10 + 5, not double.
        #expect(tree.estimateFreed(removing: [tree.find("A"), tree.find("B/file")]).atMost == 0)
        #expect(tree.estimateFreed(removing: [tree.find("C")]).atMost == 0)
        #expect(tree.estimateFreed(removing: [tree.find("C"), tree.find("B/own2")]).atLeast == 5)
    }

    @Test func `rescan finding A new clone updates the original`() throws {
        var tree = FileTree(rootPath: "/r")
        tree.appendChildren([item("a", 100, id: 1, clones: 1, cloneID: 50), item("b", folder: true, id: 2)], to: 0)
        tree.refresh()
        var newer = FileTree(rootPath: "/r/b", rootFileID: 2)
        newer.appendChildren([item("copy", 100, id: 3, clones: 2, cloneID: 50, privateSize: 0)], to: 0)
        newer.refresh()
        try tree.graft(newer, at: 2)
        #expect(tree.size(0) == 100)
        #expect(tree.estimateFreed(removing: [1]).atMost == 0)
    }

    @Test func `deleting one link lets the last one free its space`() {
        var trashed = linkedTree(), deleted = trashed
        trashed.remove([trashed.find("A/file")], released: false)
        #expect(trashed.estimateFreed(removing: [trashed.find("B/file")]).atMost == 0)
        deleted.remove([deleted.find("A/file")], released: true)
        #expect(deleted.estimateFreed(removing: [deleted.find("B/file")]).atLeast == 10)
    }

    @Test func `deleting A clone leaves the other approximate`() {
        var tree = clonePair()
        tree.remove([1], released: true)
        let estimate = tree.estimateFreed(removing: [2])
        #expect(estimate.atLeast == 0 && estimate.atMost == 100 && estimate.isApproximate)
    }

    @Test func `owner comparison uses whole paths`() {
        var tree = FileTree(rootPath: "/r")
        let first = tree.appendChildren([item("a", folder: true), item("a-file", 10, id: 7, links: 2)], to: 0)
        tree.appendChildren([item("file", 10, id: 7, links: 2)], to: first)
        tree.refresh()
        #expect(tree.flags(tree.find("a/file")).contains(.sharedCopy)) // "a-file" < "a/file"
    }
}
