import DiskKit
import FileOps
import Foundation
import Observation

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
    private(set) var couldNotSave = false

    private nonisolated struct Current {
        var id: UUID
        var date: Date
        var place: String
    }

    @ObservationIgnored private let history: ScanHistory
    @ObservationIgnored private var current: Current?
    @ObservationIgnored private var chosen: UUID?
    @ObservationIgnored private var snapshot: TreeSnapshot?
    @ObservationIgnored private var task: Task<Void, Never>?

    init(history: ScanHistory = LaunchOptions.current.history) {
        self.history = history
    }

    /// Forgets everything about the previous scan. Called before a new one is shown.
    func reset() {
        task?.cancel()
        result = nil
        baselines = []
        isReady = false
        couldNotSave = false
        current = nil
        chosen = nil
        snapshot = nil
    }

    func scanFinished(_ snapshot: TreeSnapshot, place: String) {
        current = Current(id: snapshot.scan, date: .now, place: place)
        self.snapshot = snapshot
        update(savesScan: true)
    }

    /// Something was removed or read again, so the remembered sizes and the comparison are out of date.
    func treeChanged(_ snapshot: TreeSnapshot) {
        guard current?.id == snapshot.scan else { return }
        self.snapshot = snapshot
        update(savesScan: true)
    }

    func compare(with record: ScanHistory.Record) {
        chosen = record.id
        update(savesScan: false)
    }

    func forgetEarlier() {
        guard let current, let snapshot else { return }
        let history = history
        task?.cancel()
        result = nil
        baselines = []
        task = Task {
            // The scan on screen stays, as the starting point for next time.
            await inBackground { _ in
                history.forget(current.place)
                _ = history.save(ScanSummary(snapshot.tree), id: current.id, date: current.date, for: current.place)
            }
        }
    }

    private nonisolated struct Update {
        var baselines: [ScanHistory.Record]
        var result: Result?
        var isSaved: Bool
    }

    private func update(savesScan: Bool) {
        guard let current, let snapshot else { return }
        let history = history, chosen = chosen, previous = task
        previous?.cancel()
        task = Task {
            // One at a time, so an older save can't land on top of a newer one.
            await previous?.value
            guard !Task.isCancelled else { return }
            let made = await Task.detached(priority: .userInitiated) {
                Self.makeUpdate(snapshot, current: current, chosen: chosen, savesScan: savesScan, history: history)
            }.value
            guard !Task.isCancelled, self.current?.id == current.id else { return }
            baselines = made.baselines
            result = made.result
            couldNotSave = !made.isSaved
            isReady = true
        }
    }

    private nonisolated static func makeUpdate(
        _ snapshot: TreeSnapshot, current: Current, chosen: UUID?, savesScan: Bool, history: ScanHistory
    ) -> Update {
        let tree = snapshot.tree, summary = ScanSummary(tree)
        let isSaved = !savesScan || history.save(summary, id: current.id, date: current.date, for: current.place)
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
                let comparison = ScanComparison(from: old, to: summary)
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
