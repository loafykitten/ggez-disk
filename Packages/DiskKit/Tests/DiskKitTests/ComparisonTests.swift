@testable import DiskKit
import Foundation
import Testing

private let mega: Int64 = 1_000_000

/// A tree from paths. A path ending in "/!" is a folder that couldn't be read.
private func scan(_ files: [(String, Int64)], unaccounted: Int64? = nil) -> FileTree {
    var tree = FileTree(rootPath: "/r")
    var top: [String] = [], contents: [String: [(String, Int64)]] = [:]
    func add(_ files: [(String, Int64)], to node: NodeID) {
        (top, contents) = ([], [:])
        var leaves: [(String, Int64)] = []
        for (path, size) in files {
            let parts = path.split(separator: "/", maxSplits: 1).map(String.init)
            if parts.count == 1 {
                leaves.append((path, size))
            } else {
                if contents[parts[0]] == nil { top.append(parts[0]) }
                contents[parts[0], default: []].append((parts[1], size))
            }
        }
        var items = top.map { item($0, folder: true) }
        items += leaves.filter { $0.0 != "!" }.map { item($0.0, $0.1, id: UInt64($0.1)) }
        if node == 0, unaccounted != nil {
            items.append((VolumeScan.unaccountedName, .init(kind: .synthetic)))
        }
        if leaves.contains(where: { $0.0 == "!" }) { tree.setFlag(.unreadable, on: node) }
        guard !items.isEmpty else { return }
        let first = tree.appendChildren(items, to: node)
        if node == 0, let unaccounted { tree.setSyntheticSize(unaccounted, of: first + NodeID(items.count - 1)) }
        let folders = top.map { contents[$0] ?? [] }
        for (offset, inside) in folders.enumerated() {
            add(inside, to: first + NodeID(offset))
        }
    }
    add(files, to: 0)
    tree.refresh()
    return tree
}

struct ComparisonTests {
    private func compare(_ old: FileTree, _ new: FileTree) -> ScanComparison {
        ScanComparison(from: ScanSummary(old), to: ScanSummary(new), of: new)
    }

    private func names(_ changes: [ScanComparison.Change]) -> [String] {
        changes.map { $0.path.joined(separator: "/") }
    }

    @Test func nothingChanged() {
        let tree = scan([("a/x", 50 * mega), ("b/y", 80 * mega)])
        let result = compare(tree, tree)
        #expect(result.grew.isEmpty && result.shrank.isEmpty && result.total == 0)
    }

    @Test func namesTheFileThatGrewNotTheFoldersAroundIt() {
        let old = scan([("Users/me/VM/disk.img", 100 * mega), ("Users/me/note", mega)])
        let new = scan([("Users/me/VM/disk.img", 400 * mega), ("Users/me/note", mega)])
        let result = compare(old, new)
        #expect(names(result.grew) == ["Users/me/VM/disk.img"])
        #expect(result.grew.first?.amount == 300 * mega)
        #expect(result.grew.first?.before == 100 * mega)
        #expect(result.total == 300 * mega)
    }

    @Test func manySmallAdditionsAreReportedAsTheirFolder() {
        let old = scan([("Photos/keep", 20 * mega)])
        let new = scan([("Photos/keep", 20 * mega)] + (0 ..< 40).map { ("Photos/img\($0)", 5 * mega + Int64($0)) })
        let result = compare(old, new)
        #expect(names(result.grew) == ["Photos"])
        #expect(result.grew.first?.isOnlyInOne == false)
    }

    @Test func separateCausesAreSeparateAndNeverOverlap() {
        let old = scan([("Work/a/x", 20 * mega), ("Work/b/y", 20 * mega), ("gone/z", 60 * mega)])
        let new = scan([("Work/a/x", 220 * mega), ("Work/b/y", 120 * mega), ("fresh/w", 50 * mega)])
        let result = compare(old, new)
        #expect(names(result.grew) == ["Work/a/x", "Work/b/y", "fresh/w"])
        #expect(result.grew.map(\.isOnlyInOne) == [false, false, true])
        #expect(names(result.shrank) == ["gone/z"])
        #expect(result.shrank.first?.isOnlyInOne == true)
        #expect(result.grew.reduce(0) { $0 + $1.amount } - result.shrank.reduce(0) { $0 + $1.amount } == result.total)
    }

    @Test func appsAndToolFoldersAreOneThing() {
        let old = scan([("web/index", mega)])
        let new = scan([
            ("web/index", mega), ("web/node_modules/big/x", 90 * mega), ("Apps/X.app/Contents/y", 80 * mega),
        ])
        #expect(names(compare(old, new).grew) == ["web/node_modules", "Apps/X.app"])
    }

    @Test func foldersReadableOnlyOnceAreNotGrowth() {
        let before = scan([("Library/Mail/!", 0), ("Library/x", 20 * mega)], unaccounted: 500 * mega)
        let after = scan([("Library/Mail/box", 450 * mega), ("Library/x", 20 * mega)], unaccounted: 50 * mega)
        func compare(_ old: FileTree, _ new: FileTree) -> ScanComparison {
            ScanComparison(from: ScanSummary(old, used: 520 * mega), to: ScanSummary(new, used: 520 * mega), of: new)
        }
        let result = compare(before, after)
        #expect(result.grew.isEmpty && result.shrank.isEmpty)
        #expect(result.newlyReadable == 450 * mega)
        #expect(result.total == 0)
        let back = compare(after, before)
        #expect(back.grew.isEmpty && back.shrank.isEmpty)
        #expect(back.noLongerReadable == 450 * mega)
    }

    @Test func growthNextToANewlyReadableFolderStillShows() {
        let before = scan([("Library/Mail/!", 0), ("Library/x", 20 * mega)])
        let after = scan([("Library/Mail/box", 450 * mega), ("Library/x", 90 * mega)])
        let result = compare(before, after)
        #expect(names(result.grew) == ["Library/x"])
        #expect(result.total == 70 * mega)
    }

    /// The same data in each of these folders.
    private func copies(in folders: [String], size: Int64 = 500 * mega) -> FileTree {
        var tree = FileTree(rootPath: "/r")
        let first = tree.appendChildren(folders.map { item($0, folder: true) }, to: 0)
        for index in folders.indices {
            tree.appendChildren(
                [item("game", size, id: 7, links: UInt32(folders.count), cloneID: 70)], to: first + NodeID(index)
            )
        }
        tree.refresh()
        return tree
    }

    @Test(arguments: [500 * mega, 5 * mega])
    func storageThatOnlyChangedOwnerIsNoChange(size: Int64) {
        // "A" owned the space. Without it, "B" is where it's counted, and the other way round.
        for (old, new) in [(["A", "B"], ["B"]), (["B"], ["A", "B"]), (["B"], ["B", "C"]), (["A", "B"], ["A"])] {
            let result = compare(copies(in: old, size: size), copies(in: new, size: size))
            #expect(result.grew.isEmpty && result.shrank.isEmpty, "\(old) to \(new)")
        }
    }

    @Test func deletingEveryCopyIsAChange() {
        let result = compare(copies(in: ["A", "B"]), scan([]))
        #expect(result.shrank.reduce(0) { $0 + $1.amount } == 500 * mega)
    }

    @Test func movedFilesAreNoChange() {
        let result = compare(copies(in: ["Downloads"]), copies(in: ["Movies"]))
        #expect(result.grew.isEmpty && result.shrank.isEmpty)
    }

    /// Folders holding one file each, described by the ID of its data.
    private func holding(_ folders: [(String, UInt64)], unreadable: String? = nil) -> FileTree {
        var tree = FileTree(rootPath: "/r")
        let first = tree.appendChildren(folders.map { item($0.0, folder: true) }, to: 0)
        for (index, folder) in folders.enumerated() {
            if folder.0 == unreadable {
                tree.setFlag(.unreadable, on: first + NodeID(index))
                continue
            }
            let count = UInt32(folders.count { $0.1 == folder.1 })
            tree.appendChildren(
                [item("movie", 500 * mega, id: folder.1, links: count, cloneID: folder.1)], to: first + NodeID(index)
            )
        }
        tree.refresh()
        return tree
    }

    @Test func movedAndThenReplacedIsGrowth() {
        let result = compare(holding([("Downloads", 1)]), holding([("Downloads", 2), ("Movies", 1)]))
        #expect(result.grew.reduce(0) { $0 + $1.amount } == 500 * mega)
        #expect(result.shrank.isEmpty)
        #expect(result.total == 500 * mega)
    }

    @Test func showsTheSizesThatWereReallyThere() {
        func files(_ list: [(String, Int64, UInt64)]) -> FileTree {
            var tree = FileTree(rootPath: "/r")
            tree.appendChildren(list.map { item($0.0, $0.1, id: $0.2, cloneID: $0.2) }, to: 0)
            tree.refresh()
            return tree
        }
        // The film was moved, and a smaller one saved under its old name.
        let result = compare(
            files([("film", 5000 * mega, 1)]),
            files([("film", 1000 * mega, 2), ("moved", 5000 * mega, 1)])
        )
        #expect(names(result.grew) == ["film"])
        #expect(result.grew.first?.amount == 1000 * mega)
        #expect(result.grew.first?.before == 5000 * mega && result.grew.first?.after == 1000 * mega)
    }

    @Test func growthBesideACopyThatBecameTheOwnerStillShows() {
        func folders(_ withA: Bool, photos: Int) -> FileTree {
            var tree = FileTree(rootPath: "/r")
            let links: UInt32 = withA ? 2 : 1
            let first = tree.appendChildren(
                withA ? [item("A", folder: true), item("B", folder: true)] : [item("B", folder: true)],
                to: 0
            )
            let film = item("film", 5000 * mega, id: 1, links: links, cloneID: 1)
            if withA { tree.appendChildren([film], to: first) }
            let photos = (0 ..< photos)
                .map { item("p\($0)", 5 * mega, id: UInt64(100 + $0), cloneID: UInt64(100 + $0)) }
            tree.appendChildren([film] + photos, to: withA ? first + 1 : first)
            tree.refresh()
            return tree
        }
        let result = compare(folders(true, photos: 0), folders(false, photos: 200))
        #expect(names(result.grew) == ["B"])
        #expect(result.grew.first?.amount == 1000 * mega)
        #expect(result.shrank.isEmpty)
    }

    @Test func losingAccessToOneOfTwoCopiesIsNoChange() {
        let both = holding([("A", 1), ("B", 1)]), one = holding([("A", 1), ("B", 1)], unreadable: "A")
        for result in [compare(both, one), compare(one, both)] {
            #expect(result.grew.isEmpty && result.shrank.isEmpty && result.total == 0)
        }
    }

    @Test func oneBigFileReplacingAnotherIsSeen() {
        let old = scan([("Users/me/Downloads/old.mov", 5000 * mega), ("Users/me/x", 20 * mega)])
        let new = scan([("Users/me/Downloads/new.mov", 5000 * mega), ("Users/me/x", 20 * mega)])
        let result = compare(old, new)
        #expect(names(result.grew) == ["Users/me/Downloads/new.mov"])
        #expect(names(result.shrank) == ["Users/me/Downloads/old.mov"])
        #expect(result.total == 0)
    }

    @Test func crossingTheSizeThatIsRememberedIsNotNews() {
        let small = scan([("a.bin", 9 * mega), ("b/x", 50 * mega)]), large = scan([
            ("a.bin", 11 * mega),
            ("b/x", 50 * mega),
        ])
        #expect(compare(small, large).grew.isEmpty)
        #expect(compare(large, small).shrank.isEmpty)
    }

    @Test func theDriveTotalComesFromMacOS() {
        let old = ScanSummary(scan([("a", 50 * mega)]), used: 100 * mega), tree = scan([("a", 900 * mega)])
        #expect(ScanComparison(from: old, to: ScanSummary(tree, used: 130 * mega), of: tree).total == 30 * mega)
    }

    @Test func removedItemsAreNotInTheSummary() {
        let old = scan([("a/x", 50 * mega)])
        var new = scan([("a/x", 50 * mega), ("b/y", 90 * mega)])
        new.remove([new.find("b")], released: false)
        #expect(compare(old, new).grew.isEmpty)
    }

    @Test func smallThingsAreLeftOutOfTheSummary() {
        let summary = ScanSummary(scan([("big/file", 20 * mega), ("small/file", 1000), ("locked/deep/!", 0)]))
        #expect(summary.isValid)
        #expect(Set(summary.names) == ["", "big", "locked", "file", "deep"])
        #expect(summary.names.count == 5)
    }

    @Test func damagedSummariesAreNoticed() {
        var summary = ScanSummary(scan([("a/x", 50 * mega)]))
        #expect(summary.isValid)
        summary.parents[1] = 7
        #expect(!summary.isValid)
        summary.parents[1] = 0
        summary.sizes.removeLast()
        #expect(!summary.isValid)
    }
}
