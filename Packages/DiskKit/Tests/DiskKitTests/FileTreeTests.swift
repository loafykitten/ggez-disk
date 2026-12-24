@testable import DiskKit
import Foundation
import Testing

struct FileTreeTests {
    /// /r/A/file and /r/B/file are the same 10-byte file. /r/C/own is ordinary.
    static func linkedTree() -> FileTree {
        var tree = FileTree(rootPath: "/r")
        let first = tree.appendChildren(
            [item("B", folder: true), item("A", folder: true), item("C", folder: true, id: 3)], to: 0
        )
        tree.appendChildren([item("file", 10, id: 7, links: 2)], to: first)
        tree.appendChildren([item("file", 10, id: 7, links: 2)], to: first + 1)
        tree.appendChildren([item("own", 5, id: 8, modified: 9000)], to: first + 2)
        tree.refresh()
        return tree
    }

    @Test func `totals counts and dates`() {
        let tree = Self.linkedTree()
        #expect(tree.size(0) == 15)
        #expect(tree.itemCount(0) == 6)
        #expect(tree.lastModified(0) == Date(timeIntervalSince1970: 9000))
        #expect(tree.lastModified(tree.find("A")) == Date(timeIntervalSince1970: 1000))
        #expect(tree.childrenBySize(0).map(tree.name) == ["A", "C", "B"])
    }

    @Test func `hardlink is counted once at the smallest path`() {
        let tree = Self.linkedTree()
        #expect(tree.size(tree.find("A")) == 10)
        #expect(tree.size(tree.find("B")) == 0)
        #expect(tree.flags(tree.find("B/file")).contains(.sharedCopy))
        #expect(tree.countedCopy(of: tree.find("B/file")) == tree.find("A/file"))
    }

    @Test func `removing the owner moves the size to the remaining link`() {
        var tree = Self.linkedTree()
        tree.remove([tree.find("A")], released: false)
        #expect(tree.size(0) == 15)
        #expect(tree.size(tree.find("B")) == 10)
        #expect(tree.node(at: "/r/A") == nil)
        #expect(tree.itemCount(0) == 4)
    }

    @Test func `graft replaces contents and keeps IDs`() throws {
        var tree = Self.linkedTree()
        let folder = tree.find("C"), other = tree.find("B/file")
        var newer = FileTree(rootPath: "/r/C", rootFileID: 3)
        let sub = newer.appendChildren([item("deep", folder: true), item("new", 3)], to: 0)
        newer.appendChildren([item("x", 100), item("file", 10, id: 7, links: 3)], to: sub)
        newer.refresh()
        try tree.graft(newer, at: folder)
        #expect(tree.node(at: "/r/C") == folder)
        #expect(tree.node(at: "/r/C/own") == nil)
        #expect(tree.size(tree.find("C/deep/x")) == 100)
        #expect(tree.path(tree.find("C/deep/x")) == "/r/C/deep/x")
        #expect(tree.size(0) == 113)
        #expect(tree.name(other) == "file")
        // A shared file that appears in the new part is still counted only once.
        #expect(tree.flags(tree.find("C/deep/file")).contains(.sharedCopy))

        var empty = FileTree(rootPath: "/r/C", rootFileID: 3)
        empty.refresh()
        try tree.graft(empty, at: folder)
        #expect(tree.size(0) == 10)
        #expect(tree.children(folder).isEmpty)
    }

    @Test func `path lookup and names`() {
        var tree = FileTree(rootPath: "/")
        tree.appendChildren([item("a:b", 1), item("cafe\u{301}", 2)], to: 0)
        tree.refresh()
        #expect(tree.name(1) == "a/b")
        #expect(tree.path(1) == "/a:b")
        #expect(tree.node(at: "/a:b") == 1)
        #expect(tree.node(at: "/missing") == nil)
        #expect(tree.isInside(1, 0))
        #expect(!tree.isInside(1, 2))
    }

    // MARK: Freed space

    @Test func `nested selection counts once`() {
        let tree = Self.linkedTree()
        let estimate = tree.estimateFreed(removing: [tree.find("C"), tree.find("C/own"), tree.find("C")])
        #expect(estimate.atLeast == 5)
        #expect(estimate.itemCount == 2)
        #expect(estimate.isPrecise)
    }

    @Test func `hardlink frees only when every link is selected`() {
        let tree = Self.linkedTree()
        let one = tree.estimateFreed(removing: [tree.find("A")])
        #expect(one.atMost == 0)
        #expect(one.hasOutsideLinks)
        let both = tree.estimateFreed(removing: [tree.find("A"), tree.find("B")])
        #expect(both.atLeast == 10)
        #expect(both.atMost == 10)
        #expect(!both.hasOutsideLinks)
    }

    @Test func `full clones never promise the shared part`() {
        var tree = FileTree(rootPath: "/r")
        // a and b are full clones. A third, modified clone somewhere may still hold the blocks.
        tree.appendChildren([
            item("a", 100_000_000, id: 1, clones: 2, cloneID: 9, privateSize: 0),
            item("b", 100_000_000, id: 2, clones: 2, cloneID: 9, privateSize: 0),
        ], to: 0)
        tree.refresh()
        #expect(tree.size(0) == 100_000_000)
        let one = tree.estimateFreed(removing: [1])
        #expect(one.atLeast == 0 && one.atMost == 0)
        let both = tree.estimateFreed(removing: [1, 2])
        #expect(both.atLeast == 0 && both.atMost == 100_000_000)
        #expect(!both.isPrecise)
    }

    @Test func `missing private size is approximate`() {
        var tree = FileTree(rootPath: "/r")
        var file = item("a", 100)
        file.1.flags = []
        tree.appendChildren([file], to: 0)
        tree.refresh()
        let estimate = tree.estimateFreed(removing: [1])
        #expect(estimate.isApproximate && estimate.atLeast == 0 && estimate.atMost == 100)
    }

    @Test func `preview keeps folder totals`() {
        var tree = FileTree(rootPath: "/r")
        let folder = tree.appendChildren([item("big", folder: true)], to: 0)
        tree.appendChildren(
            [item("shared", 5000, id: 7, links: 2)] + (0 ..< 100).map { item("f\($0)", Int64($0)) },
            to: folder
        )
        tree.addToPreview(9950, from: folder)
        let preview = tree.summary(depth: 3, limit: 10)
        #expect(preview.size(0) == 9950)
        #expect(preview.children(preview.find("big")).count == 10)
        let copiedShared = preview.find("big/shared")
        #expect(!preview.flags(copiedShared).contains(.hasSharedEntry))
        #expect(preview.sharedStorage(copiedShared) == nil)
    }
}

struct PathMapperTests {
    @Test func findsItemsInEitherSpelling() {
        var tree = FileTree(rootPath: "/System/Volumes/Data")
        let users = tree.appendChildren([item("Users", folder: true)], to: 0)
        let file = tree.appendChildren([item("x", 1)], to: users)
        tree.refresh()
        #expect(tree.node(atFinderPath: "/Users/x") == file)
        #expect(tree.node(atFinderPath: "/System/Volumes/Data/Users/x") == file)
        #expect(tree.node(atFinderPath: "/") == 0)
        #expect(tree.node(atFinderPath: "/Volumes/USB/x") == nil)
    }

    private let mapper = PathMapper(table: "/Users\tUsers\n/usr/local\tusr/local\n/private\tprivate\n")

    @Test(arguments: [
        ("/System/Volumes/Data/Users/x", "/Users/x"),
        ("/System/Volumes/Data/Users", "/Users"),
        ("/System/Volumes/Data", "/"),
        ("/System/Volumes/Data/UsersOther", "/System/Volumes/Data/UsersOther"),
        ("/System/Volumes/Data/usr/local/bin", "/usr/local/bin"),
        ("/System/Volumes/Data/.Spotlight-V100", "/System/Volumes/Data/.Spotlight-V100"),
        ("/System/Volumes/Database/x", "/System/Volumes/Database/x"),
        ("/Volumes/USB/x", "/Volumes/USB/x"),
    ])
    func translates(path: String, expected: String) {
        #expect(mapper.finderPath(path) == expected)
    }

    @Test func `reads the real table`() {
        #expect(PathMapper.system.finderPath("/System/Volumes/Data/Users/x") == "/Users/x")
        #expect(PathMapper.system.finderPath("/System/Volumes/Data/private/var") == "/private/var")
    }
}
