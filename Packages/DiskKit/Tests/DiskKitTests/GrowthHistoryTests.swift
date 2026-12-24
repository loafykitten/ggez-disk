@testable import DiskKit
import Foundation
import Testing

struct GrowthHistoryTests {
    private static let mega: Int64 = 1_000_000

    /// Sizes in MB by path. Nil means the folder couldn't be read.
    private func summary(_ sizes: [String: Int64?]) -> ScanSummary {
        var summary = ScanSummary(FileTree(rootPath: "/r"))
        summary.parents = [-1]
        summary.names = [""]
        summary.kinds = [.folder]
        summary.sizes = [0]
        var places: [String: Int32] = ["": 0]
        for (path, size) in sizes.sorted(by: { $0.key < $1.key }) {
            let parent = (path as NSString).deletingLastPathComponent
            places[path] = Int32(summary.names.count)
            summary.parents.append(places[parent]!)
            summary.names.append((path as NSString).lastPathComponent)
            summary.kinds.append(.folder)
            summary.sizes.append((size ?? 0) * Self.mega)
            if size == nil { summary.unreadable.insert(Int32(summary.names.count - 1)) }
        }
        summary.fullSizes = summary.sizes
        return summary
    }

    private func history(_ scans: [[String: Int64?]]) -> GrowthHistory {
        GrowthHistory(scans.enumerated().map {
            (Date(timeIntervalSince1970: Double($0.offset) * 7 * 86400), summary($0.element))
        })
    }

    @Test func findsWhatComesBack() throws {
        let result = history([
            ["a": 5000, "a/cache": 3000], ["a": 2100, "a/cache": 100], ["a": 5000, "a/cache": 3000],
            ["a": 2000, "a/cache": 0], ["a": 4500, "a/cache": 2500],
        ])
        // Told once, at the folder it happens in.
        #expect(result.items.map(\.path) == [["a", "cache"]])
        let item = try #require(result.items.first)
        #expect(item.pattern == .comesBack(times: 2, days: 7))
        #expect(item.amount == 5400 * Self.mega)
        #expect(item.points.count == 5)
    }

    @Test func findsWhatKeepsGrowing() {
        let result = history([
            ["a": 1000, "b": 1000],
            ["a": 1300, "b": 900],
            ["a": 1290, "b": 1000],
            ["a": 1700, "b": 950],
        ])
        #expect(result.items.map(\.path) == [["a"]])
        #expect(result.items.first?.pattern == .keepsGrowing)
        #expect(result.items.first?.amount == 700 * Self.mega)
    }

    @Test func aFolderAboveIsToldWhenMuchElseChanges() {
        let result = history([
            ["a": 9000, "a/x": 1000, "a/y": 1000], ["a": 100, "a/x": 0, "a/y": 0], [
                "a": 9000,
                "a/x": 1000,
                "a/y": 1000,
            ],
        ])
        #expect(result.items.map(\.path) == [["a"], ["a", "x"], ["a", "y"]] || result.items.map(\.path) == [
            ["a"],
            ["a", "y"],
            ["a", "x"],
        ])
    }

    @Test func unreadableIsNotEmpty() {
        #expect(history([["a": 3000], ["a": nil], ["a": 3000]]).items.isEmpty)
        #expect(history([
            ["a": 3000, "a/b": 3000],
            ["a": nil, "a/b": 0],
            ["a": 3000, "a/b": 3000],
            ["a": 3000, "a/b": 3000],
        ]).items.isEmpty)
    }

    @Test func aHiddenPartIsNotGrowthOfTheWhole() {
        #expect(history([["a": 510, "a/b": 500], ["a": 10, "a/b": nil], ["a": 510, "a/b": 500]]).items.isEmpty)
        // What happens beside it is still seen.
        let result = history([
            ["a": 1500, "a/b": 500, "a/c": 1000], ["a": 0, "a/b": nil, "a/c": 0], ["a": 1500, "a/b": 500, "a/c": 1000],
        ])
        #expect(result.items.map(\.path) == [["a", "c"]])
    }

    /// Listed only in part, with all of its size known all the same.
    @Test func aPartlyReadFolderStillCounts() {
        var scans = [["a": 510, "a/b": 500], ["a": 510, "a/b": 500], ["a": 510, "a/b": 500]].map(summary)
        scans[1].unreadable = [2]
        let result = GrowthHistory(scans.enumerated().map { (
            Date(timeIntervalSince1970: Double($0.offset) * 86400),
            $0.element
        ) })
        #expect(result.items.isEmpty)
    }

    @Test func needsEnoughScansAndEnoughSize() {
        #expect(history([["a": 3000], ["a": 0]]).items.isEmpty)
        #expect(history([["a": 90], ["a": 0], ["a": 90]]).items.isEmpty)
        #expect(history([["a": 3000], ["a": 2990], ["a": 3000]]).items.isEmpty)
    }

    @Test func storageChangingOwnerIsNotGrowth() {
        var scans = [["a": 3000], ["a": 0], ["a": 3000]].map(summary)
        for index in scans.indices {
            scans[index].fullSizes = [0, 3000 * Self.mega]
        }
        let result = GrowthHistory(scans.enumerated()
            .map { (Date(timeIntervalSince1970: Double($0.offset)), $0.element) })
        #expect(result.items.isEmpty)
    }
}
