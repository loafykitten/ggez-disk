import AppKit
import DiskKit
import FileOps
import Observation

/// Items the user collected, and the operations on them. Collecting never touches a file.
@Observable
final class Basket {
    struct Item: Identifiable, Equatable {
        var target: ScanTarget
        var node: NodeID
        var name: String
        var path: String
        var size: Int64
        var file: FileItem

        var id: String {
            path
        }
    }

    enum Work: Equatable {
        case planning(String)
        case running(String)
    }

    /// Something finished and the user should see how it went.
    struct Report: Identifiable {
        let id = UUID()
        var title: String
        var detail: String
        var problems: [Problem]
        var isSuccess: Bool

        struct Problem: Identifiable {
            var id: String {
                name + message
            }

            var name: String
            var message: String
            var path: String
        }
    }

    private(set) var items: [Item] = []
    private(set) var estimates: [ScanTarget: FreedEstimate] = [:]
    private(set) var work: Work?
    private(set) var progress = OperationProgress()
    var isExpanded = false
    var refusalNotice: String?
    var report: Report?
    var deletionPlan: DeletionPlan?
    var movePlan: MovePlan?

    let policy: SafetyPolicy
    private let journal = Journal()
    private weak var model: AppModel?
    private var operations: FileOperations?
    private var estimateTask: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        policy = SafetyPolicy(confinement: LaunchOptions.current.confinement)
    }

    var isBusy: Bool {
        work != nil
    }

    // MARK: Collecting

    func contains(_ node: NodeID, in target: ScanTarget) -> Bool {
        items.contains { $0.node == node && $0.target == target }
    }

    func refusal(for node: NodeID, in session: ScanSession) -> String? {
        guard let tree = session.tree else { return "This hasn't been scanned." }
        switch tree.kind(node) {
        case .synthetic: return "This isn't a file, so it can't be removed here."
        default: break
        }
        if node == FileTree.root, case .volume = session.target { return Refusal.driveItself.message }
        if tree.flags(node).contains(.mountPoint) { return Refusal.driveItself.message }
        return policy.refusal(for: tree.path(node))?.message
    }

    func add(_ nodes: [NodeID], from session: ScanSession) {
        guard !isBusy, let tree = session.tree else { return }
        refusalNotice = nil
        for node in tree.withoutNested(nodes) {
            if let reason = refusal(for: node, in: session) {
                refusalNotice = "“\(tree.name(node))” can't be added. \(reason)"
                continue
            }
            // Already in here as part of a folder.
            let mine = items.filter { $0.target == session.target }
            if mine.contains(where: { tree.isInside(node, $0.node) }) { continue }
            items.removeAll { $0.target == session.target && tree.isInside($0.node, node) }
            let file = FileItem(tree: tree, node: node)
            // The same file reached through another scan, such as a folder scanned on its own.
            items.removeAll { $0.file.path == file.path || $0.file.path.hasPrefix(file.path + "/") }
            if items.contains(where: { file.path.hasPrefix($0.file.path + "/") }) { continue }
            items.append(Item(
                target: session.target, node: node, name: tree.name(node), path: tree.path(node),
                size: tree.size(node), file: file
            ))
        }
        updateEstimate()
    }

    func toggle(_ node: NodeID, from session: ScanSession) {
        if contains(node, in: session.target) {
            remove(items.filter { $0.node == node && $0.target == session.target })
        } else {
            add([node], from: session)
        }
    }

    func remove(_ gone: [Item]) {
        guard !isBusy else { return }
        items.removeAll(where: gone.contains)
        updateEstimate()
    }

    func empty() {
        guard !isBusy else { return }
        items = []
        isExpanded = false
        updateEstimate()
    }

    /// Drops items that a rescan showed to be gone, and refreshes the sizes of the rest.
    func refresh(_ target: ScanTarget) {
        guard let tree = model?.sessions[target]?.tree else {
            items.removeAll { $0.target == target }
            updateEstimate()
            return
        }
        items = items.compactMap { item in
            guard item.target == target else { return item }
            guard let node = tree.node(at: item.path), tree.fileID(node) == item.file.fileID else { return nil }
            var item = item
            item.node = node
            item.size = tree.size(node)
            item.file = FileItem(tree: tree, node: node)
            return item
        }
        updateEstimate()
    }

    private func updateEstimate() {
        estimateTask?.cancel()
        if items.isEmpty { isExpanded = false }
        let groups = Dictionary(grouping: items, by: \.target)
        let work = groups.compactMap { target, items in
            model?.sessions[target]?.snapshot.map { (target, $0, items.map(\.node)) }
        }
        estimateTask = Task {
            let result = await Task.detached {
                Dictionary(uniqueKeysWithValues: work.map { target, snapshot, nodes in
                    (target, snapshot.tree.estimateFreed(removing: nodes))
                })
            }.value
            if !Task.isCancelled { estimates = result }
        }
    }

    var totalSize: Int64 {
        items.reduce(0) { $0 + $1.size }
    }

    /// Adding up separate drives is safe, because storage is never shared between them.
    var estimate: FreedEstimate {
        estimates.values.reduce(into: FreedEstimate()) { sum, next in
            sum.atLeast += next.atLeast
            sum.atMost += next.atMost
            sum.itemCount += next.itemCount
            sum.shownSize += next.shownSize
            sum.hasOutsideLinks = sum.hasOutsideLinks || next.hasOutsideLinks
            sum.sharesStorage = sum.sharesStorage || next.sharesStorage
            sum.isApproximate = sum.isApproximate || next.isApproximate
            sum.hasUnreadable = sum.hasUnreadable || next.hasUnreadable
        }
    }

    // MARK: Operations

    private func makeOperations() -> FileOperations {
        let operations = FileOperations(policy: policy, journal: journal) { [weak self] progress in
            // Reports arrive from the worker for every file; the screen needs far fewer.
            guard ProgressGate.shared.shouldPass(progress) else { return }
            Task { @MainActor in self?.progress = progress }
        }
        self.operations = operations
        progress = OperationProgress()
        return operations
    }

    func cancel() {
        operations?.cancel()
    }

    func moveToTrash() {
        guard !isBusy, !items.isEmpty else { return }
        let files = items.map(\.file), operations = makeOperations()
        let sizes = Dictionary(uniqueKeysWithValues: items.map { ($0.file.path, $0.size) })
        work = .running("Moving to the Trash")
        Task {
            let results = await FileOperations.onWorkerThread { operations.trash(files) }
            await finish(results, released: false)
            let done = results.filter(\.isGone)
            model?.trashReminder.add(done, sizes: sizes)
            // When everything worked, the reminder banner already says so.
            if done.count < results.count {
                show(
                    results,
                    success: "Moved \(done.count.counted("item")) to the Trash",
                    detail: "Empty the Trash to get the space back."
                )
            }
        }
    }

    func prepareDeletion() {
        guard !isBusy, !items.isEmpty else { return }
        let files = items.map(\.file), operations = makeOperations()
        work = .planning("Checking what will be deleted")
        Task {
            let plan = await FileOperations.onWorkerThread { operations.planDeletion(of: files) }
            work = nil
            if operations.wasCancelled { return }
            if plan.items.isEmpty {
                show(plan.problems, success: "", detail: "")
            } else {
                deletionPlan = plan
            }
        }
    }

    func confirmDeletion(_ plan: DeletionPlan) {
        deletionPlan = nil
        guard !isBusy else { return }
        let operations = makeOperations()
        let places = Set(plan.items.map { ($0.item.path as NSString).deletingLastPathComponent })
        work = .running("Deleting")
        Task {
            let before = await Self.freeSpace(places)
            let results = await FileOperations.onWorkerThread { operations.deletePermanently(plan) }
            await finish(results, released: true)
            try? await Task.sleep(for: .milliseconds(600)) // macOS updates free space a moment later.
            let freed = await Self.freeSpace(places) - before
            let count = results.filter(\.isGone).count
            show(
                results + plan.problems,
                success: "Deleted \(count.counted("item"))",
                detail: freed > 1_000_000 ? "\(freed.formattedSize) more free space."
                    : "Free space hasn't changed yet. Snapshots or copies may still be using it."
            )
        }
    }

    private nonisolated static func freeSpace(_ folders: Set<String>) async -> Int64 {
        await Task.detached {
            // Each drive once, however many folders were on it.
            var seen: Set<FileSystemID> = []
            return folders.reduce(0) { sum, folder in
                guard let drive = Volume.fileSystem(at: folder), seen.insert(drive).inserted else { return sum }
                return sum + (Volume.availableSpace(at: folder) ?? 0)
            }
        }.value
    }

    func chooseDestination() {
        guard !isBusy, !items.isEmpty else { return }
        if LaunchOptions.current.isTestMode, let folder = LaunchOptions.current.moveDestination {
            return prepareMove(to: folder)
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        panel.message = "Choose where to move \(items.count == 1 ? "“\(items[0].name)”" : items.count.counted("item"))."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        prepareMove(to: url.path(percentEncoded: false))
    }

    func prepareMove(to folder: String) {
        guard !isBusy, !items.isEmpty else { return }
        let files = items.map(\.file), operations = makeOperations()
        work = .planning("Checking the move")
        Task {
            let result = await FileOperations.onWorkerThread { () -> Result<MovePlan, OperationError> in
                guard let resolved = realpath(folder, nil) else { return .failure(.missing) }
                defer { free(resolved) }
                do throws(OperationError) {
                    return try .success(operations.planMove(of: files, to: String(cString: resolved)))
                } catch {
                    return .failure(error)
                }
            }
            work = nil
            if operations.wasCancelled { return }
            switch result {
            case let .failure(error):
                report = Report(title: "Can't move there", detail: error.message, problems: [], isSuccess: false)
            case let .success(plan) where plan.items.isEmpty:
                show(plan.problems, success: "", detail: "")
            case let .success(plan):
                movePlan = plan
            }
        }
    }

    func confirmMove(_ plan: MovePlan) {
        movePlan = nil
        guard !isBusy else { return }
        let operations = makeOperations()
        let sizes = Dictionary(uniqueKeysWithValues: items.map { ($0.file.path, $0.size) })
        work = .running(plan.isSameDrive ? "Moving" : "Copying and checking")
        Task {
            let results = await FileOperations.onWorkerThread { operations.move(plan) }
            await finish(results, released: false)
            let done = results.filter(\.isGone)
            let trashed = results.filter { if case .moved = $0.outcome { true } else { false } }
            if !trashed.isEmpty { model?.trashReminder.add(trashed, sizes: sizes) }
            show(
                results + plan.problems,
                success: "Moved \(done.count.counted("item"))",
                detail: trashed.isEmpty ? "Moving within one drive doesn't free any space."
                    : "The copies were checked. The originals are in the Trash; empty it to get the space back."
            )
        }
    }

    private func finish(_ results: [OperationResult], released: Bool) async {
        let gone = Set(results.filter(\.isGone).map(\.item.path))
        let finished = items.filter { gone.contains($0.file.path) }
        for (target, items) in Dictionary(grouping: finished, by: \.target) {
            await model?.sessions[target]?.removeFromTree(items.map(\.node), released: released)
        }
        items.removeAll { gone.contains($0.file.path) }
        work = nil
        operations = nil
        updateEstimate()
        await model?.refreshVolumes()
    }

    private func show(_ results: [OperationResult], success: String, detail: String) {
        let problems = results.compactMap { result -> Report.Problem? in
            let name = result.item.name.replacing(":", with: "/")
            switch result.outcome {
            case let .failed(error): return .init(name: name, message: error.message, path: result.item.path)
            case let .copied(_, reason):
                return .init(
                    name: name,
                    message: "Copied, but the original was kept. \(reason)",
                    path: result.item.path
                )
            default: return nil
            }
        }
        let anyDone = results.contains(where: \.isGone)
        report = Report(
            title: anyDone ? success : "Nothing was changed", detail: anyDone ? detail : "",
            problems: problems, isSuccess: problems.isEmpty
        )
        if results.contains(where: { if case .copied = $0.outcome { true } else { false } }), !anyDone {
            report?.title = "Copied, with the originals kept"
        }
    }

    // MARK: Interrupted work

    /// Items set aside or half-copied when the app last stopped.
    private(set) var unfinished: [Journal.Unfinished] = []
    /// The same, on drives that aren't connected.
    private(set) var waitingDrives: [String] = []

    func checkUnfinished() async {
        guard !isBusy else { return }
        let journal = journal
        let work = await Task.detached { journal.unfinished() }.value
        // A test run mustn't offer to touch real leftovers, nor the other way round.
        unfinished = work.found
            .filter { policy.refusal(forDestination: ($0.folder as NSString).deletingLastPathComponent) == nil }
        waitingDrives = Array(Set(work.waiting.filter { $0.purpose == .deleting }.map(\.driveName))).sorted()
    }

    func resolveUnfinished() {
        guard !isBusy, !unfinished.isEmpty else { return }
        let list = unfinished, operations = makeOperations()
        work = .running("Putting things back")
        Task {
            let problems = await FileOperations.onWorkerThread {
                list.compactMap { work -> Report.Problem? in
                    do throws(OperationError) {
                        switch work.entry.purpose {
                        case .deleting: try operations.putBack(work)
                        case .copying: try operations.discardUnfinishedCopy(work)
                        }
                        return nil
                    } catch {
                        return .init(name: work.entry.itemName, message: error.message, path: work.folder)
                    }
                }
            }
            work = nil
            self.operations = nil
            if !problems.isEmpty {
                report = Report(
                    title: "Some items couldn't be put back",
                    detail: "",
                    problems: problems,
                    isSuccess: false
                )
            }
            await checkUnfinished()
        }
    }
}

/// Lets through at most 15 progress reports a second, plus every change of phase.
private final nonisolated class ProgressGate: @unchecked Sendable {
    static let shared = ProgressGate()
    private let lock = NSLock()
    private var last = ContinuousClock.now
    private var phase: OperationProgress.Phase?

    func shouldPass(_ progress: OperationProgress) -> Bool {
        lock.withLock {
            let now = ContinuousClock.now
            guard phase != progress.phase || now - last > .milliseconds(66) else { return false }
            last = now
            phase = progress.phase
            return true
        }
    }
}
