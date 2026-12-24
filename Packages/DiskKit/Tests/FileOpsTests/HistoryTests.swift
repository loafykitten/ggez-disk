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
}
