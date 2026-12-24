@testable import DiskKit
@testable import FileOps
import Foundation
import Testing

struct HistoryTests {
    private func withHistory(_ body: (ScanHistory, URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ggez-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        try body(ScanHistory(folder: folder), folder)
    }

    private var summary: ScanSummary {
        var tree = FileTree(rootPath: "/r")
        tree.refresh()
        return ScanSummary(tree)
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func savesAndReadsBack() throws {
        try withHistory { history, folder in
            #expect(history.save(summary, id: UUID(), date: start, for: "drive"))
            let record = try #require(history.records(for: "drive").first)
            #expect(record.date == start)
            #expect(history.summary(record) == summary)
            #expect(history.records(for: "other drive").isEmpty)
            let mode = try FileManager.default.attributesOfItem(atPath: record.file.path)[.posixPermissions] as? Int
            #expect(mode == 0o600)
            // Damage is noticed, not believed.
            try Data("nonsense".utf8).write(to: record.file)
            #expect(history.summary(record) == nil)
            _ = folder
        }
    }

    @Test func damagedNotesAboutUsedSpaceAreReadAgain() throws {
        try withHistory { history, folder in
            for (day, used) in [(0.0, Int64(1_000_000_000)), (1, 2_000_000_000)] {
                var scan = summary
                scan.used = used
                history.save(scan, id: UUID(), date: start.addingTimeInterval(day * 86400), for: "d")
            }
            let right: [Int64] = [1_000_000_000, 2_000_000_000]
            #expect(history.usedSpaces(for: "d").map(\.used) == right)
            let note = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)?
                .compactMap { $0 as? URL }.first { $0.lastPathComponent == "used.json" })
            let text = try String(contentsOf: note, encoding: .utf8)
            for bad in ["-9223372036854775808", "9223372036854775807", "9000000000"] {
                try text.replacing("2000000000", with: bad).write(to: note, atomically: true, encoding: .utf8)
                #expect(history.usedSpaces(for: "d").map(\.used) == right)
            }
            try Data("{".utf8).write(to: note)
            #expect(history.usedSpaces(for: "d").map(\.used) == right)
        }
    }

    @Test func quickRepeatsDoNotPushOutTheUsefulOne() throws {
        try withHistory { history, _ in
            let ids = (0 ..< 4).map { _ in UUID() }
            let dates = [0, 86400, 86400 + 300, 86400 + 600].map { start.addingTimeInterval($0) }
            for (id, date) in zip(ids, dates) {
                history.save(summary, id: id, date: date, for: "d")
            }
            let records = history.records(for: "d")
            #expect(records.map(\.id) == [ids[0], ids[3]])
            #expect(history.baseline(for: ids[3], at: dates[3], in: records)?.id == ids[0])
        }
    }

    @Test func comparesWithTheOneBeforeWhenThatIsAllThereIs() throws {
        try withHistory { history, _ in
            let first = UUID(), second = UUID()
            history.save(summary, id: first, date: start, for: "d")
            #expect(history.baseline(for: first, at: start, in: history.records(for: "d")) == nil)
            history.save(summary, id: second, date: start.addingTimeInterval(60), for: "d")
            let records = history.records(for: "d")
            #expect(records.count == 2)
            #expect(history.baseline(for: second, at: start.addingTimeInterval(60), in: records)?.id == first)
        }
    }

    @Test func savingAgainUpdatesAndOldOnesGo() throws {
        try withHistory { history, _ in
            let id = UUID()
            history.save(summary, id: id, date: start, for: "d")
            history.save(summary, id: id, date: start, for: "d")
            #expect(history.records(for: "d").count == 1)
            for day in 1 ... 40 {
                history.save(summary, id: UUID(), date: start.addingTimeInterval(Double(day) * 86400), for: "d")
            }
            let records = history.records(for: "d")
            #expect(records.count == 30)
            #expect(records.last?.date == start.addingTimeInterval(40 * 86400))
            history.forget("d")
            #expect(history.records(for: "d").isEmpty)
        }
    }

    @Test func usedSpacesReadsFromCacheAndDetectsExternalChanges() throws {
        try withHistory { history, _ in
            var s1 = summary
            s1.used = 100_000_000_000
            var s2 = summary
            s2.used = 105_000_000_000
            var s3 = summary
            s3.used = nil
            let d1 = start, d2 = start.addingTimeInterval(86400), d3 = start.addingTimeInterval(172_800)
            #expect(history.save(s1, id: UUID(), date: d1, for: "vol"))
            #expect(history.save(s2, id: UUID(), date: d2, for: "vol"))
            #expect(history.save(s3, id: UUID(), date: d3, for: "vol"))
            let cached = history.usedSpaces(for: "vol")
            #expect(cached.map(\.date) == [d1, d2])
            #expect(cached.map(\.used) == [100_000_000_000, 105_000_000_000])

            // Deleting the cache still backfills identically from the scan files.
            let records = history.records(for: "vol")
            let dir = try #require(records.first).file.deletingLastPathComponent()
            try FileManager.default.removeItem(at: dir.appending(path: "used.json"))
            let backfilled = history.usedSpaces(for: "vol")
            #expect(backfilled.map(\.used) == [100_000_000_000, 105_000_000_000])

            // Corrupting a scan file invalidates its cached entry.
            try Data("broken".utf8).write(to: records[0].file)
            let afterCorrupt = history.usedSpaces(for: "vol")
            #expect(afterCorrupt.map(\.used) == [105_000_000_000])
        }
    }
}
