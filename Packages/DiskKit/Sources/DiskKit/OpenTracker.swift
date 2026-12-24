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

    private let attempts = Mutex<[NodeID: Attempt]>([:])

    func begin(_ node: NodeID, path: String, at now: ContinuousClock.Instant = .now) {
        attempts.withLock { $0[node] = Attempt(path: path, started: now) }
    }

    func end(_ node: NodeID) {
        _ = attempts.withLock { $0.removeValue(forKey: node) }
    }

    var folders: [NodeID] {
        attempts.withLock { Array($0.keys) }
    }

    /// The folder that has been waiting longest, if that's at least this long.
    func waiting(atLeast limit: Duration, now: ContinuousClock.Instant = .now) -> String? {
        let oldest = attempts.withLock { $0.values.min { $0.started < $1.started } }
        guard let oldest, now - oldest.started >= limit else { return nil }
        return oldest.path
    }
}
