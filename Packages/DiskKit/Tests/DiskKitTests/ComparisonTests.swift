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
        ScanComparison(from: ScanSummary(old), to: ScanSummary(new))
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

    @Test func storageThatOnlyChangedOwnerIsNotGrowth() {
        func linked(_ folders: [String]) -> FileTree {
            var tree = FileTree(rootPath: "/r")
            let first = tree.appendChildren(folders.map { item($0, folder: true) }, to: 0)
            for index in folders.indices {
                tree.appendChildren(
                    [item("game", 500 * mega, id: 7, links: UInt32(folders.count))], to: first + NodeID(index)
                )
            }
            tree.refresh()
            return tree
        }
        // "A" owned the space. Without it, "B" is where it's counted.
        let result = compare(linked(["A", "B"]), linked(["B"]))
        #expect(result.grew.isEmpty)
        #expect(compare(linked(["B"]), linked(["B", "C"])).grew.isEmpty) // A new link takes no space.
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
