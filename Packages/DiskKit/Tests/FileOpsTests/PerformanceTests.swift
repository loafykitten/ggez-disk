@testable import DiskKit
@testable import FileOps
import Foundation
import Testing

/// Run with `GGEZ_PERF=1 swift test --package-path Packages/DiskKit -c release --filter FileOpsPerformanceTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["GGEZ_PERF"] != nil), .serialized)
struct FileOpsPerformanceTests {
    private func measure(_ name: String, warmup: Bool = true, _ body: () throws -> Void) rethrows {
        if warmup { try body() }
        let time = try ContinuousClock().measure(body)
        print("PERF \(name): \(time.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
    }

    @Test func scanHistoryUsedReads() {
        // Build a summary with ~30,000 items to mimic a real drive scan.
        var tree = FileTree(rootPath: "/r")
        var level: [NodeID] = [0]
        while tree.count < 120_000 {
            var next: [NodeID] = []
            for folder in level where tree.count < 120_000 {
                let folders = folder == 0 ? 20 : 3
                var batch = FileTree.Batch()
                for index in 0 ..< folders {
                    batch.add(FileTree.NewItem(
                        kind: .directory, flags: [], logicalSize: 0, allocatedSize: 0, privateSize: 0,
                        fileID: 0, modified: 1000, linkCount: 1, cloneCount: 0, cloneID: 0
                    ), name: Array("folder-\(index)".utf8))
                }
                for index in 0 ..< 10 {
                    batch.add(FileTree.NewItem(
                        kind: .file, flags: .hasPrivateSize, logicalSize: 2_000_000, allocatedSize: 2_000_000,
                        privateSize: 2_000_000, fileID: 0, modified: 1000, linkCount: 1, cloneCount: 0, cloneID: 0
                    ), name: Array("file-\(index).bin".utf8))
                }
                let first = tree.appendChildren(batch, to: folder)
                next += (0 ..< folders).map { first + NodeID($0) }
            }
            level = next
        }
        tree.refresh()
        let summary = ScanSummary(tree, used: 420_000_000_000)

        let dir = FileManager.default.temporaryDirectory.appending(path: "ggez-perf-history-\(UUID())")
        defer { try? FileManager.default.removeItem(at: dir) }
        let history = ScanHistory(folder: dir)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        for day in 0 ..< 30 {
            var copy = summary
            copy.used = 400_000_000_000 + Int64(day) * 2_000_000_000
            #expect(history.save(copy, id: UUID(), date: start.addingTimeInterval(Double(day) * 86400), for: "vol"))
        }
        print("PERF scan history items per summary: \(summary.names.count)")
        measure("storage events (30 full decodes)") {
            let records = history.records(for: "vol")
            let values = records.compactMap { history.summary($0)?.used }
            #expect(values.count == 30)
        }
        measure("storage events (30 cached usedSpaces)") {
            let values = history.usedSpaces(for: "vol")
            #expect(values.count == 30)
        }
    }

    @Test func archiveCheckerThroughput() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "ggez-perf-archive-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        let dataDir = base.appending(path: "data")
        let savedDir = base.appending(path: "saved")
        try FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)

        // 8 × 32 MB large files (256 MB) + 512 × 256 KB medium files (128 MB) = 384 MB total.
        let chunk = Data((0 ..< (1 << 18)).map { UInt8($0 & 0xFF) }) // 256 KB
        let big = Data(repeating: 0x5A, count: 32 << 20)
        for i in 0 ..< 8 {
            try big.write(to: dataDir.appending(path: "big-\(i).bin"))
        }
        for group in 0 ..< 16 {
            let sub = dataDir.appending(path: "dir-\(group)")
            try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
            for i in 0 ..< 32 {
                try chunk.write(to: sub.appending(path: "file-\(i).dat"))
            }
        }

        let checker = ArchiveChecker(folder: savedDir)
        var remembered: Archive?
        try measure("archive remember (384 MB, 520 files)", warmup: false) {
            remembered = try checker.remember(dataDir.path)
        }
        let archive = try #require(remembered)
        try measure("archive check (384 MB, 520 files)", warmup: false) {
            let report = try checker.check(archive, at: dataDir.path)
            #expect(report.isIntact)
        }
    }
}
