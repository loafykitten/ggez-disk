import Foundation
import Synchronization

/// Tells long-running background work that nobody is waiting for it any more.
final nonisolated class CancelFlag: Sendable {
    private let value = Atomic<Bool>(false)

    var isSet: Bool {
        value.load(ordering: .relaxed)
    }

    func set() {
        value.store(true, ordering: .relaxed)
    }
}

/// Runs heavy work off the main thread. Cancelling the calling task raises the flag for the work.
nonisolated func inBackground<T: Sendable>(
    priority: TaskPriority = .userInitiated,
    _ work: @escaping @Sendable (CancelFlag) -> T
) async -> T {
    let flag = CancelFlag()
    return await withTaskCancellationHandler {
        await Task.detached(priority: priority) { work(flag) }.value
    } onCancel: {
        flag.set()
    }
}
