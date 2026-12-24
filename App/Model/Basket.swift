import AppKit
import DiskKit
import FileOps
import Observation

/// Items the user collected, and the operations on them. Collecting never touches a file.
@Observable
final class Basket {
    nonisolated struct Item: Identifiable, Equatable {
        var target: ScanTarget
        /// Valid in the scan below, and nowhere else.
        var node: NodeID
        var scan: UUID
        var name: String
        var size: Int64
        /// What operations act on: the exact file, by location, drive and ID.
        var file: FileItem
        /// One spelling per location, so the same file found by two scans is recognised.
        var location: String

        var id: String {
            location
        }

        init(target: ScanTarget, snapshot: TreeSnapshot, node: NodeID) {
            let tree = snapshot.tree
            self.target = target
            self.node = node
            scan = snapshot.scan
            name = tree.name(node)
            size = tree.size(node)
            file = FileItem(tree: tree, node: node)
            location = PathMapper.system.finderPath(file.path)
        }
    }

    enum Work: Equatable {
        case planning(String)
        case running(String)
    }

    /// Something finished and the user should see how it went.
    nonisolated struct Report: Identifiable {
        let id = UUID()
        var title: String
        var detail = ""
        var problems: [Problem] = []
        var isSuccess: Bool

        nonisolated struct Problem: Identifiable {
            var name: String
            var message: String
            var path: String

            var id: String {
                path + message
            }

            init(name: String, message: String, path: String) {
                self.name = name.replacing(":", with: "/")
                self.message = message
                self.path = path
            }

            init?(_ result: OperationResult) {
                switch result.outcome {
                case let .failed(error):
                    self.init(name: result.item.name, message: error.message, path: result.item.path)
                case let .copied(_, reason):
                    self.init(
                        name: result.item.name,
                        message: "Copied, but the original was kept. \(reason)",
                        path: result.item.path
                    )
                default: return nil
                }
            }
        }
    }

    private nonisolated struct ItemKey: Hashable {
        var scan: UUID
        var node: NodeID
    }

    private(set) var items: [Item] = [] {
        didSet {
            itemKeys = Set(items.map { ItemKey(scan: $0.scan, node: $0.node) })
        }
    }

    private var itemKeys: Set<ItemKey> = []
    /// Goes up when the user empties the Basket, so additions still being checked are dropped too.
    @ObservationIgnored private var emptyCount = 0
    private(set) var estimate = FreedEstimate()
    private(set) var work: Work?
    private(set) var progress = OperationProgress()
    var isExpanded = false
    var refusalNotice: String?
    var report: Report?
    var deletionPlan: DeletionPlan?
    var movePlan: MovePlan?
    /// What the items being copied to another drive give back here. Renamed ones free nothing.
    private(set) var moveEstimate: FreedEstimate?
    /// Items set aside or half-copied when the app last stopped.
    private(set) var interruptedDeletes: [Journal.Unfinished] = []
    private(set) var interruptedCopies: [Journal.Unfinished] = []
    /// Interrupted deletes on drives that aren't connected.
    private(set) var waitingDrives: [String] = []

    let policy: SafetyPolicy
    private let journal = LaunchOptions.current.journal
    private weak var model: AppModel?
    @ObservationIgnored private var operations: FileOperations?
    @ObservationIgnored private var estimateTask: Task<Void, Never>?

    init(model: AppModel) {
        self.model = model
        policy = SafetyPolicy(confinement: LaunchOptions.current.confinement)
    }

    var isBusy: Bool {
        work != nil
    }

    var totalSize: Int64 {
        items.reduce(0) { $0 + $1.size }
    }

    // MARK: Collecting

    func contains(_ node: NodeID, in session: ScanSession) -> Bool {
        guard let scan = session.snapshot?.scan else { return false }
        return itemKeys.contains(ItemKey(scan: scan, node: node))
    }

    func add(_ nodes: [NodeID], from session: ScanSession) {
        guard !isBusy, let snapshot = session.snapshot else { return }
        refusalNotice = nil
        let policy = policy, target = session.target, existing = items, emptied = emptyCount
        let isWholeDrive = if case .volume = target { true } else { false }
        Task {
            // The safety check asks the file system, which can be slow, so it can't run here.
            let (items, refusal) = await inBackground { _ in
                Self.collect(
                    nodes, from: snapshot, target: target, isWholeDrive: isWholeDrive, into: existing, policy: policy
                )
            }
            guard emptied == emptyCount, model?.sessions[target] === session else { return }
            // Something else changed the Basket or the results meanwhile. Rare enough to just retry.
            guard self.items == existing, session.snapshot === snapshot else {
                if session.snapshot?.scan == snapshot.scan { add(nodes, from: session) }
                return
            }
            guard !isBusy else { return }
            self.items = items
            refusalNotice = refusal
            updateEstimate()
        }
    }

    private nonisolated static func collect(
        _ nodes: [NodeID], from snapshot: TreeSnapshot, target: ScanTarget, isWholeDrive: Bool,
        into existing: [Item], policy: SafetyPolicy
    ) -> (items: [Item], refusal: String?) {
        let tree = snapshot.tree
        let valid = nodes.filter { snapshot.isCurrent($0, from: snapshot.scan) }
        var refused: [(name: String, reason: String)] = []
        var added: [Item] = []
        for node in tree.withoutNested(valid) {
            let reason: String? = if tree.kind(node) == .synthetic {
                "This isn't a file, so it can't be removed here."
            } else if (node == FileTree.root && isWholeDrive) || tree.flags(node).contains(.mountPoint) {
                Refusal.driveItself.message
            } else {
                policy.refusal(for: tree.path(node))?.message
            }
            if let reason {
                refused.append((tree.name(node), reason))
            } else {
                added.append(Item(target: target, snapshot: snapshot, node: node))
            }
        }
        // Keep only the outermost of everything, old and new, whichever scan it came from.
        let locations = Set((existing + added).map(\.location))
        var seen: Set<String> = []
        let items = (existing + added).filter { item in
            var parent = (item.location as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if locations.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return seen.insert(item.location).inserted
        }
        let notice: String? = if refused.count > 1 {
            "\(refused.count.counted("item")) can't be added, because macOS or this drive needs them."
        } else {
            refused.first.map { "“\($0.name)” can't be added. \($0.reason)" }
        }
        return (items, notice)
    }

    /// The results an item was chosen in, if they're still the ones on screen.
    func currentTree(for item: Item) -> FileTree? {
        guard let snapshot = model?.sessions[item.target]?.snapshot, snapshot.isCurrent(item.node, from: item.scan)
        else { return nil }
        return snapshot.tree
    }

    func toggle(_ node: NodeID, from session: ScanSession) {
        if contains(node, in: session) {
            remove(items.filter { $0.node == node && $0.scan == session.snapshot?.scan })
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
        emptyCount += 1
        updateEstimate()
    }

    /// After a scan or rescan, finds each item again by location, drive, ID and kind. Anything
    /// that isn't exactly what the user chose is dropped.
    func refresh(_ target: ScanTarget) {
        let snapshot = model?.sessions[target]?.snapshot
        items = items.compactMap { item in
            guard item.target == target else { return item }
            guard let snapshot, let node = snapshot.tree.node(for: item.file) else { return nil }
            return Item(target: target, snapshot: snapshot, node: node)
        }
        updateEstimate()
    }

    private func updateEstimate() {
        estimateTask?.cancel()
        if items.isEmpty { isExpanded = false }
        let selections = selections(of: items)
        estimateTask = Task {
            let result = await inBackground { _ in FreedEstimate(removing: selections) }
            if !Task.isCancelled { estimate = result }
        }
    }

    private func selections(of items: [Item]) -> [FreedEstimate.Selection] {
        Dictionary(grouping: items, by: \.target).compactMap { target, items in
            guard let snapshot = model?.sessions[target]?.snapshot else { return nil }
            return .init(tree: snapshot.tree, nodes: items.filter { $0.scan == snapshot.scan }.map(\.node))
        }
    }

    // MARK: Operations

    private func makeOperations() -> FileOperations {
        let gate = ProgressGate()
        let operations = FileOperations(policy: policy, journal: journal) { [weak self] progress in
            // Reports arrive from the worker for every file; the screen needs far fewer.
            guard gate.shouldPass(progress) else { return }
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
        let chosen = items, operations = makeOperations()
        work = .running("Moving to the Trash")
        Task {
            let results = await FileOperations.onWorkerThread { operations.trash(chosen.map(\.file)) }
            await remind(results, chosen: chosen)
            await finish(results, released: false)
            let count = results.count(where: \.isGone)
            // When everything worked, the reminder banner already says so.
            if count < results.count {
                show(
                    results, success: "Moved \(count.counted("item")) to the Trash",
                    detail: "Empty the Trash to get the space back."
                )
            }
            endWork()
        }
    }

    /// Notes what's in the Trash before anything else, so quitting right now doesn't lose it.
    private func remind(_ results: [OperationResult], chosen: [Item]) async {
        let trashed = results.filter { result in
            switch result.outcome {
            case .trashed, .moved: true
            default: false
            }
        }
        guard !trashed.isEmpty else { return }
        let paths = Set(trashed.map(\.item.path))
        let chosen = chosen.filter { paths.contains($0.file.path) }
        let selections = selections(of: chosen)
        let estimate = await inBackground { _ in FreedEstimate(removing: selections) }
        let sizes = Dictionary(chosen.map { ($0.file.path, $0.size) }, uniquingKeysWith: { first, _ in first })
        model?.trashReminder.add(trashed, freeing: estimate, sizes: sizes)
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
        let folders = Set(plan.items.map { ($0.item.path as NSString).deletingLastPathComponent })
        work = .running("Deleting")
        Task {
            let before = await inBackground { _ in FreeSpace(folders: folders) }
            let results = await FileOperations.onWorkerThread { operations.deletePermanently(plan) }
            try? await Task.sleep(for: .milliseconds(600)) // macOS updates free space a moment later.
            let freed = await inBackground { _ in before.gained() }
            await finish(results, released: true)
            let count = results.count(where: \.isGone)
            let detail = switch freed {
            case let freed? where freed > 1_000_000: "\(freed.formattedSize) more free space."
            case .some: "Free space hasn't changed yet. Snapshots or copies may still be using it."
            case nil: ""
            }
            show(results + plan.problems, success: "Deleted \(count.counted("item"))", detail: detail)
            endWork()
        }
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
            // Busy until the plan is on screen, so it always matches what's in the Basket.
            defer { work = nil }
            if operations.wasCancelled { return }
            switch result {
            case let .failure(error):
                report = Report(title: "Can't move there", detail: error.message, isSuccess: false)
            case let .success(plan) where plan.items.isEmpty:
                show(plan.problems, success: "", detail: "")
            case let .success(plan):
                let copied = Set(plan.copiedItems.map(\.path))
                let selections = selections(of: items.filter { copied.contains($0.file.path) })
                moveEstimate = await inBackground { _ in FreedEstimate(removing: selections) }
                movePlan = plan
            }
        }
    }

    func confirmMove(_ plan: MovePlan) {
        movePlan = nil
        guard !isBusy else { return }
        let chosen = items, operations = makeOperations()
        work = .running(plan.copiedCount == 0 ? "Moving" : "Copying and checking")
        Task {
            let results = await FileOperations.onWorkerThread { operations.move(plan) }
            await remind(results, chosen: chosen)
            await finish(results, released: false)
            await model?.showArrivals(in: plan.destination)
            let copied = results.count { if case .moved = $0.outcome { true } else { false } }
            let renamed = results.count { if case .movedOnSameDrive = $0.outcome { true } else { false } }
            var detail: [String] = []
            if copied > 0 {
                detail
                    .append("The copies were checked. The originals are in the Trash; empty it to get the space back.")
            }
            if renamed > 0 {
                detail.append(copied > 0
                    ? "\(renamed.counted("item")) stayed on the same drive, which frees no space."
                    : "Moving within one drive doesn't free any space.")
            }
            show(
                results + plan.problems,
                success: "Moved \((copied + renamed).counted("item"))",
                detail: detail.joined(separator: " ")
            )
            endWork()
        }
    }

    /// Brings every scan up to date. The Basket stays busy until that's done, so quitting waits.
    private func finish(_ results: [OperationResult], released: Bool) async {
        if !LaunchOptions.current.isTestMode { await inBackground { _ in OperationLog().append(results) } }
        let gone = results.filter(\.isGone).map(\.item)
        // Stuck aside: no longer where it was. Partly deleted: only reading it again tells what's left.
        let stuck = results.filter { if case .failed(.leftAside) = $0.outcome { true } else { false } }.map(\.item)
        let partial = results.filter { if case .failed(.partlyDeleted) = $0.outcome { true } else { false } }
            .map(\.item)
        let paths = Set((gone + stuck).map(\.path))
        var shares: [FileSystemID: FileTree.ReleasedShares] = [:]
        if released {
            let deleted = Set(gone.map(\.path))
            for selection in selections(of: items.filter { deleted.contains($0.file.path) }) {
                shares[selection.tree.fileSystem, default: .init()].merge(selection.tree.shares(of: selection.nodes))
            }
        }
        for session in model?.sessions.values.map(\.self) ?? [] {
            await session.remove(gone, released: shares)
            await session.remove(stuck)
            for item in partial {
                if let node = session.tree?.node(for: item) { await session.rescanFolder(node) }
            }
        }
        items.removeAll { paths.contains($0.file.path) }
        await model?.refreshVolumes()
        await checkInterrupted()
        updateEstimate()
    }

    /// The last step of every operation. Until then nothing else can start, and quitting waits.
    private func endWork() {
        operations = nil
        work = nil
    }

    private func show(_ results: [OperationResult], success: String, detail: String) {
        let problems = results.compactMap(Report.Problem.init)
        let isAnyDone = results.contains(where: \.isGone)
        let isAnyCopied = results.contains { if case .copied = $0.outcome { true } else { false } }
        let isAnyPartial = results.contains { result in
            switch result.outcome {
            case .failed(.partlyDeleted), .failed(.leftAside): true
            default: false
            }
        }
        let title = if isAnyDone {
            success
        } else if isAnyPartial {
            "This was only partly done"
        } else if isAnyCopied {
            "Copied, with the originals kept"
        } else {
            "Nothing was changed"
        }
        report = Report(
            title: title, detail: isAnyDone ? detail : "", problems: problems, isSuccess: problems.isEmpty
        )
    }

    // MARK: Interrupted work

    func checkInterrupted() async {
        let journal = journal, policy = policy
        let (found, waiting) = await inBackground { _ in
            let work = journal.unfinished()
            // A test run mustn't offer to touch real leftovers.
            let allowed = work.found.filter {
                policy.refusal(forDestination: ($0.folder as NSString).deletingLastPathComponent) == nil
            }
            return (allowed, work.waiting)
        }
        interruptedDeletes = found.filter { $0.entry.purpose == .deleting }
        interruptedCopies = found.filter { $0.entry.purpose == .copying }
        waitingDrives = Array(Set(waiting.filter { $0.purpose == .deleting }.map(\.driveName))).sorted()
    }

    func putBackInterrupted() {
        resolve(interruptedDeletes, title: "Putting things back") { operations, work throws(OperationError) in
            try operations.putBack(work)
        }
    }

    func discardInterruptedCopies() {
        resolve(
            interruptedCopies,
            title: "Moving unfinished copies to the Trash"
        ) { operations, work throws(OperationError) in
            try operations.discardUnfinishedCopy(work)
        }
    }

    private func resolve(
        _ list: [Journal.Unfinished], title: String,
        _ action: @escaping @Sendable (FileOperations, Journal.Unfinished) throws(OperationError) -> Void
    ) {
        guard !isBusy, !list.isEmpty else { return }
        let operations = makeOperations()
        work = .running(title)
        Task {
            let problems = await FileOperations.onWorkerThread {
                list.compactMap { work -> Report.Problem? in
                    do throws(OperationError) {
                        try action(operations, work)
                        return nil
                    } catch {
                        return .init(name: work.entry.itemName, message: error.message, path: work.folder)
                    }
                }
            }
            await checkInterrupted()
            self.operations = nil
            work = nil
            if !problems.isEmpty {
                report = Report(title: "Some items need your help", problems: problems, isSuccess: false)
            }
        }
    }
}

/// Free space before an operation, to compare with afterwards.
private nonisolated struct FreeSpace {
    private var pools: [(folder: String, available: Int64)] = []

    init(folders: Set<String>) {
        var seen: Set<String> = []
        for folder in folders.sorted() {
            guard let pool = Volume.spacePool(at: folder), let available = Volume.availableSpace(at: folder),
                  seen.insert(pool).inserted
            else { continue }
            pools.append((folder, available))
        }
    }

    /// Nil when it can't be measured, for example because the drive was disconnected.
    func gained() -> Int64? {
        var total: Int64 = 0
        for pool in pools {
            guard let now = Volume.availableSpace(at: pool.folder) else { return nil }
            total += now - pool.available
        }
        return pools.isEmpty ? nil : total
    }
}

/// Lets through at most 15 progress reports a second, plus every change of phase.
private final nonisolated class ProgressGate: @unchecked Sendable {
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
