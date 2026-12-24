import DiskKit
import FileOps
import Foundation
import Observation
import Synchronization

/// Compares a finished scan with an earlier one of the same place, and remembers it for next time.
@Observable
final class ScanChanges {
    struct Row: Identifiable {
        var change: ScanComparison.Change
        /// The item in the current scan, if it's still there.
        var node: NodeID?

        var id: [String] {
            change.path
        }
    }

    struct Result {
        /// The scan that the item IDs belong to.
        var scan: UUID
        var baseline: ScanHistory.Record
        var comparison: ScanComparison
        var grew: [Row]
        var shrank: [Row]
    }

    private(set) var result: Result?
    /// Earlier scans that can be compared with, latest first.
    private(set) var baselines: [ScanHistory.Record] = []
    /// False until the history has been looked at, so nothing is claimed too early.
    private(set) var isReady = false
    /// What all the saved scans together say. Worked out when someone asks.
    private(set) var growth: GrowthHistory?
    private(set) var couldNotSave = false
    /// The drive has nothing to recognise it by, so its scans can't be told from another drive's.
    private(set) var isUnrecognizable = false

    private nonisolated struct Current {
        var id: UUID
        var date: Date
        var place: String
        /// For a whole drive, where to ask how full it is.
        var drivePath: String?
        let measured = MeasuredUse()
    }

    /// How full the drive was when the scan was last saved. Comparing it with another scan later
    /// mustn't mix in what happened on the drive since.
    private final nonisolated class MeasuredUse: Sendable {
        private let bytes = Mutex<Int64?>(nil)

        func measure(_ path: String?) {
            let now = path.flatMap(Volume.usedSpace)
            bytes.withLock { $0 = now }
        }

        var value: Int64? {
            bytes.withLock(\.self)
        }
    }

    @ObservationIgnored private let history: ScanHistory
    @ObservationIgnored private var current: Current?
    @ObservationIgnored private var chosen: UUID?
    @ObservationIgnored private var snapshot: TreeSnapshot?
    /// The last piece of work. Each one waits for the one before, so saves happen in order and none
    /// is lost; only the latest gets to show its result.
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var latest = 0

    init(history: ScanHistory = LaunchOptions.current.history) {
        self.history = history
    }

    /// Forgets everything about the previous scan. Called before a new one is shown.
    func reset() {
        latest += 1
        result = nil
        growth = nil
        baselines = []
        isReady = false
        couldNotSave = false
        isUnrecognizable = false
        current = nil
        chosen = nil
        snapshot = nil
    }

    func scanFinished(_ snapshot: TreeSnapshot, place: String?, drivePath: String?) {
        guard let place else {
            isUnrecognizable = true
            isReady = true
            return
        }
        current = Current(id: snapshot.scan, date: .now, place: place, drivePath: drivePath)
        self.snapshot = snapshot
        update(savesScan: true)
    }

    /// Something was removed or read again, so the remembered sizes and the comparison are out of date.
    func treeChanged(_ snapshot: TreeSnapshot) {
        guard current?.id == snapshot.scan else { return }
        self.snapshot = snapshot
        update(savesScan: true)
    }

    func loadGrowth() async {
        guard let current else { return }
        // The scan on screen is saved first, so it takes part.
        await task?.value
        let history = history
        let made = await inBackground { flag in
            GrowthHistory(history.records(for: current.place).filter { $0.date <= current.date }.compactMap { record in
                flag.isSet ? nil : history.summary(record).map { (record.date, $0) }
            })
        }
        if !Task.isCancelled, self.current?.id == current.id { growth = made }
    }

    func compare(with record: ScanHistory.Record) {
        chosen = record.id
        update(savesScan: false)
    }

    func forgetEarlier() {
        guard let current, let snapshot else { return }
        let history = history
        result = nil
        baselines = []
        chosen = nil
        perform {
            // The scan on screen stays, as the starting point for next time.
            history.forget(current.place)
            return Self.makeUpdate(snapshot, current: current, chosen: nil, savesScan: true, history: history)
        }
    }

    private nonisolated struct Update {
        var baselines: [ScanHistory.Record]
        var result: Result?
        /// Nil when nothing had to be saved.
        var isSaved: Bool?
    }

    private func update(savesScan: Bool) {
        guard let current, let snapshot else { return }
        let history = history, chosen = chosen
        perform {
            Self.makeUpdate(snapshot, current: current, chosen: chosen, savesScan: savesScan, history: history)
        }
    }

    private func perform(_ work: @escaping @Sendable () -> Update) {
        let previous = task
        latest += 1
        let number = latest
        task = Task {
            await previous?.value
            let made = await Task.detached(priority: .userInitiated, operation: work).value
            guard number == latest else { return }
            baselines = made.baselines
            result = made.result
            if let isSaved = made.isSaved { couldNotSave = !isSaved }
            isReady = true
        }
    }

    private nonisolated static func makeUpdate(
        _ snapshot: TreeSnapshot, current: Current, chosen: UUID?, savesScan: Bool, history: ScanHistory
    ) -> Update {
        let tree = snapshot.tree
        if savesScan { current.measured.measure(current.drivePath) }
        let summary = ScanSummary(tree, used: current.measured.value)
        let isSaved = !savesScan ? nil : history.save(summary, id: current.id, date: current.date, for: current.place)
        let records = history.records(for: current.place)
        var earlier = records.filter { $0.id != current.id && $0.date <= current.date }
        let preferred = earlier.first { $0.id == chosen } ?? history.baseline(
            for: current.id,
            at: current.date,
            in: records
        )
        // A damaged file is skipped in favour of the next best.
        var baseline = preferred
        while let candidate = baseline {
            if let old = history.summary(candidate) {
                let comparison = ScanComparison(from: old, to: summary, of: tree)
                func rows(_ changes: [ScanComparison.Change]) -> [Row] {
                    changes.map { change in
                        let path = (tree.rootPath == "/" ? "" : tree.rootPath) + "/" + change.path
                            .joined(separator: "/")
                        return Row(change: change, node: tree.node(at: path))
                    }
                }
                return Update(
                    baselines: earlier.reversed(),
                    result: Result(
                        scan: snapshot.scan, baseline: candidate, comparison: comparison,
                        grew: rows(comparison.grew), shrank: rows(comparison.shrank)
                    ),
                    isSaved: isSaved
                )
            }
            earlier.removeAll { $0.id == candidate.id }
            baseline = earlier.last
        }
        return Update(baselines: [], result: nil, isSaved: isSaved)
    }
}
