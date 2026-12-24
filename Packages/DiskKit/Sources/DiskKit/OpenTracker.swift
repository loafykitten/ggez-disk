import Foundation
import Synchronization

/// Which folders are being opened right now, and since when.
///
/// Opening a folder is normally instant. When macOS wants to ask the user for permission, the call
/// doesn't return until they answer, and nothing else says why.
final class OpenTracker: Sendable {
    private struct Attempt {
        var path: String
        var started: ContinuousClock.Instant
    }

    private final class Slot: Sendable {
        let attempt = Mutex<Attempt?>(nil)
    }

    private let slots: [Slot]

    init(workers: Int) {
        slots = (0 ..< max(1, workers)).map { _ in Slot() }
    }

    func begin(worker: Int, path: String, at now: ContinuousClock.Instant = .now) {
        slots[worker].attempt.withLock { $0 = Attempt(path: path, started: now) }
    }

    func end(worker: Int) {
        slots[worker].attempt.withLock { $0 = nil }
    }

    /// The folder that has been waiting longest, if that's at least this long.
    func waiting(atLeast limit: Duration, now: ContinuousClock.Instant = .now) -> String? {
        var oldest: Attempt?
        for slot in slots {
            if let attempt = slot.attempt.withLock({ $0 }) {
                if let current = oldest {
                    if attempt.started < current.started { oldest = attempt }
                } else {
                    oldest = attempt
                }
            }
        }
        guard let oldest, now - oldest.started >= limit else { return nil }
        return oldest.path
    }
}
