@testable import DiskKit
import Foundation
import Testing

/// Run with `GGEZ_PERF=1 swift test -c release --filter PerformanceTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["GGEZ_PERF"] != nil), .serialized)
struct PerformanceTests {
    /// About 3 million items in 300,000 folders, shaped like a developer's drive.
    private static let big: FileTree = {
        var tree = FileTree(rootPath: "/r")
        var random = SystemRandomNumberGenerator()
        var level: [NodeID] = [0]
        while tree.count < 3_000_000 {
            var next: [NodeID] = []
            for folder in level where tree.count < 3_000_000 {
                let folders = folder == 0 ? 30 : 3
                let first = tree.appendChildren(
                    (0 ..< folders).map { item("folder number \($0)", folder: true) }
                        + (0 ..< 27).map { index in
                            item("some file name \(index).swift", Int64.random(in: 1 ... 10_000_000, using: &random))
                        }, to: folder
                )
                next += (0 ..< folders).map { first + NodeID($0) }
            }
            level = next
        }
        tree.refresh()
        return tree
    }()

    private func measure(_ name: String, limit: Duration, _ body: () -> Void) {
        body() // Warm up.
        let time = ContinuousClock().measure(body)
        print("PERF \(name): \(time.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
        #expect(time < limit, "\(name)")
    }

    @Test func everythingStaysFast() {
        let tree = Self.big
        #expect(tree.count >= 3_000_000)
        measure("search common", limit: .milliseconds(200)) { _ = tree.search("file") }
        measure("search rare", limit: .milliseconds(200)) { _ = tree.search("zebra") }
        measure("largest folders", limit: .milliseconds(200)) { _ = tree.largest(LargestQuery()) }
        var files = LargestQuery()
        files.subject = .files
        measure("largest files", limit: .milliseconds(200)) { _ = tree.largest(files) }
        measure("chart at root", limit: .milliseconds(50)) { _ = FolderContents(tree: tree, folder: 0) }
        measure("cleanup ideas", limit: .milliseconds(1500)) { _ = CleanupIdea.find(in: tree) }
        measure("remember a scan", limit: .milliseconds(1500)) { _ = ScanSummary(tree) }
        let summary = ScanSummary(tree)
        measure("compare scans", limit: .milliseconds(1500)) { _ = ScanComparison(from: summary, to: summary, of: tree)
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        if let data = try? encoder.encode(summary), let packed = try? (data as NSData).compressed(using: .lzfse) {
            print("PERF remembered items: \(summary.names.count), on disk: \(packed.length / 1000) KB")
        }
        measure("remove a folder", limit: .milliseconds(500)) {
            var copy = tree
            copy.remove([1], released: false)
        }
    }

    @Test func growthHistoryStaysFast() {
        // 30 scans of a drive with ~35,000 kept items each, with some folders cycling or growing.
        let base = ScanSummary(Self.big, used: 500_000_000_000)
        var scans: [(date: Date, summary: ScanSummary)] = []
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0 ..< 30 {
            var copy = base
            copy.used = 500_000_000_000 + Int64(index) * 1_000_000_000
            for place in copy.sizes.indices where place % 100 == 1 {
                let delta = Int64(index) * 20_000_000
                copy.sizes[place] += delta
                copy.fullSizes[place] += delta
            }
            for place in copy.sizes.indices where place % 250 == 2 {
                let size: Int64 = index % 2 == 0 ? 500_000_000 : 10_000_000
                copy.sizes[place] = size
                copy.fullSizes[place] = size
            }
            if index == 10, copy.names.count > 50 { copy.unreadable.insert(50) }
            scans.append((start.addingTimeInterval(Double(index) * 86400), copy))
        }
        print("PERF growth summary items: \(base.names.count)")
        measure("growth history (30 scans)", limit: .milliseconds(5000)) {
            let result = GrowthHistory(scans)
            #expect(result.scans == 30)
        }
    }
}
