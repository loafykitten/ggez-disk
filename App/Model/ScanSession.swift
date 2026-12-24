import DiskKit
import FileOps
import Foundation
import HelperKit
import Observation
import ProcessKit
import Synchronization

/// What the user asked to scan.
nonisolated enum ScanTarget: Hashable, Identifiable {
    case volume(String)
    case folder(String)

    var id: Self {
        self
    }

    var path: String {
        switch self {
        case let .volume(path), let .folder(path): path
        }
    }
}

/// Shares one tree between views without copying its arrays around.
final nonisolated class TreeSnapshot: Sendable {
    let tree: FileTree
    /// The scan this came from. Item IDs mean nothing in the results of any other scan.
    let scan: UUID

    init(_ tree: FileTree, scan: UUID) {
        self.tree = tree
        self.scan = scan
    }

    /// The ID is safe to use: it's from this scan and the item is still there.
    func isCurrent(_ node: NodeID, from scan: UUID) -> Bool {
        scan == self.scan && Int(node) < tree.count && !tree.isRemoved(node)
    }
}

/// Items removed while a scan was reading. It may have seen them before they went, so its results
/// must have them taken out again.
private final nonisolated class RemovalLog: Sendable {
    private let entries = Mutex<[[FileItem]]>([])

    var count: Int {
        entries.withLock(\.count)
    }

    func add(_ files: [FileItem]) {
        entries.withLock { $0.append(files) }
    }

    func clear() {
        entries.withLock { $0 = [] }
    }

    func apply(to tree: inout FileTree) {
        // The scan may have read the remaining links before or after, so their counts stay as they
        // are. That can only make the freed space look smaller than it is.
        let nodes = entries.withLock { $0.flatMap(\.self) }.compactMap { tree.node(for: $0) }
        if !nodes.isEmpty { tree.remove(nodes, released: false) }
    }
}

/// One scanned drive or folder, and where the user is looking inside it.
@Observable
final class ScanSession: Identifiable {
    enum Phase: Equatable {
        case idle
        case scanning
        case finished(ScanResult.Outcome)
        case failed(String)
    }

    enum Tab: String, CaseIterable, Identifiable {
        case browse = "Browse", largest = "Largest", changes = "Changes", cleanup = "Cleanup"
        var id: Self {
            self
        }
    }

    struct Preview {
        var tree: TreeSnapshot
        var layout: SunburstLayout
    }

    let target: ScanTarget
    var volume: Volume?
    private(set) var phase = Phase.idle
    private(set) var progress = ScanProgress()
    private(set) var elapsed: TimeInterval = 0
    /// A folder macOS isn't opening, probably because it's asking the user for permission.
    private(set) var waitingFolder: String?
    private(set) var snapshot: TreeSnapshot?
    /// Goes up every time the tree changes, so views and tasks can tell.
    private(set) var revision = 0
    /// The folder on screen. Follows `current` a moment later, once its chart is ready.
    private(set) var contents: FolderContents?
    private(set) var preview: Preview?
    private(set) var isRescanning = false
    /// Folders the user might care about that couldn't be read.
    private(set) var unreadableCount = 0
    /// Those that macOS keeps private. Full Disk Access opens most of them.
    private(set) var privateCount = 0
    /// Those where something went wrong, rather than being off limits.
    private(set) var failedCount = 0
    let changes = ScanChanges()
    /// What the helper found in folders this scan couldn't read.
    private(set) var hiddenSpace: HiddenSpace?
    private(set) var isMeasuringHidden = false
    var hidesUnreadableNotice = false
    var notice: String?

    var tab = Tab.browse {
        didSet {
            guard tab != oldValue else { return }
            searchText = ""
            // A selection the user can't see must not be acted on.
            selection = []
        }
    }

    var selection: Set<NodeID> = []
    var hovered: NodeID?
    var showsAllRows = false {
        didSet { if showsAllRows != oldValue { refreshContents() } }
    }

    private(set) var current = FileTree.root
    private(set) var backStack: [NodeID] = []
    private(set) var forwardStack: [NodeID] = []

    // MARK: Finding

    var searchText = "" {
        didSet {
            guard searchText != oldValue else { return }
            selection = []
            search()
        }
    }

    var isSearching = false
    private(set) var searchResult: SearchResult?
    var largestQuery = LargestQuery() {
        didSet {
            guard largestQuery != oldValue else { return }
            selection = []
            findLargest()
        }
    }

    private(set) var largest: [NodeID]?
    private(set) var ideas: [CleanupIdea]?

    /// Builds a short-lived path filter for ranking and cleanup queries on a tree root.
    @ObservationIgnored var makeDisplayFilter: @Sendable (String) -> @Sendable (String) -> Bool = { _ in { _ in true } }
    /// Called after a scan or rescan, when sizes and items may have changed.
    @ObservationIgnored var onTreeReplaced: () -> Void = {}

    @ObservationIgnored private var scanner: DiskScanner?
    @ObservationIgnored private var rescanner: DiskScanner?
    @ObservationIgnored private var isRescanCancelled = false
    /// Identifies the latest scan, so a slow earlier one can't overwrite it.
    @ObservationIgnored private var scanID = UUID()
    /// What to go back to if a new scan is cancelled before it starts.
    @ObservationIgnored private var phaseBeforeScan = Phase.idle
    @ObservationIgnored private let removals = RemovalLog()
    @ObservationIgnored private var contentsTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var largestTask: Task<Void, Never>?
    @ObservationIgnored private var ideasTask: Task<Void, Never>?

    init(target: ScanTarget, volume: Volume? = nil) {
        self.target = target
        self.volume = volume
    }

    var name: String {
        volume?.name ?? (PathMapper.system.finderPath(target.path) as NSString).lastPathComponent
    }

    /// Names what is scanned in the history: by the drive's permanent ID, because names and
    /// locations can belong to another drive next time. Nil if the drive has no such ID.
    private nonisolated static func place(of target: ScanTarget) -> String? {
        guard let drive = Volume.permanentID(at: target.path) else { return nil }
        return switch target {
        case .volume: "volume:" + drive
        case let .folder(path): "folder:" + drive + ":" + PathMapper.system.finderPath(path)
        }
    }

    var tree: FileTree? {
        snapshot?.tree
    }

    /// Reading files, for the whole scan or one folder of it.
    var isReading: Bool {
        isScanning || isRescanning
    }

    /// Browsing is what's on screen, rather than another tab or search results.
    var isBrowsing: Bool {
        tree != nil && !isScanning && tab == .browse && searchText.isEmpty
    }

    var isScanning: Bool {
        phase == .scanning
    }

    // MARK: Scanning

    func startScan() {
        guard !isScanning, !isRescanning else { return }
        let volume = volume, path = target.path, id = UUID()
        scanID = id
        phaseBeforeScan = phase
        removals.clear()
        phase = .scanning
        progress = ScanProgress()
        elapsed = 0
        preview = nil
        notice = nil
        waitingFolder = nil
        Task {
            // Opening the starting folder can block, on a slow drive or on a permission prompt.
            let watcher = Task {
                try? await Task.sleep(for: .seconds(3))
                if !Task.isCancelled, scanID == id, isScanning { waitingFolder = path }
            }
            let held = LaunchOptions.current.heldFolder
            let made = await Task.detached { Self.makeScanner(volume: volume, path: path, holding: held) }.value
            watcher.cancel()
            guard scanID == id, isScanning else { return }
            waitingFolder = nil
            switch made {
            case let .failure(error):
                phase = .failed(Self.describe(error))
            case let .success(scanner):
                self.scanner = scanner
                await run(scanner, volume: volume, id: id)
            }
        }
    }

    private nonisolated static func makeScanner(
        volume: Volume?, path: String, holding held: String? = nil
    ) -> Result<DiskScanner, ScanError> {
        var onOpen: (@Sendable (String) -> Void)?
        #if DEBUG
            if let held {
                onOpen = { path in if path.hasSuffix("/" + held) { Thread.sleep(forTimeInterval: 600) } }
            }
        #endif
        do throws(ScanError) {
            if let volume { return try .success(VolumeScan.scanner(for: volume, onOpen: onOpen)) }
            return try .success(DiskScanner(path: path, onOpen: onOpen))
        } catch {
            return .failure(error)
        }
    }

    private func run(_ scanner: DiskScanner, volume: Volume?, id: UUID) async {
        let started = Date.now
        let ticker = Task {
            while !Task.isCancelled {
                let update = await Task.detached {
                    let tree = TreeSnapshot(scanner.preview(), scan: id)
                    let layout = SunburstLayout(tree: tree.tree, root: FileTree.root)
                    return (scanner.progress, Preview(tree: tree, layout: layout), scanner.waitingFolder())
                }.value
                guard !Task.isCancelled, scanID == id else { return }
                (progress, preview, waitingFolder) = update
                elapsed = Date.now.timeIntervalSince(started)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let result = await scanner.run()
        ticker.cancel()
        let target = target
        let finishedPlace = await inBackground { _ in Self.place(of: target) }
        let removals = removals
        var finished: (tree: FileTree, unreadable: (all: Int, isPrivate: Int, hasFailed: Int))
        var applied: Int
        repeat {
            applied = removals.count
            finished = await inBackground { _ in
                var tree = result.tree
                removals.apply(to: &tree)
                if let volume, result.outcome == .complete { Self.account(volume, in: &tree) }
                return (tree, tree.unreadableCounts)
            }
        } while removals.count != applied && scanID == id
        guard scanID == id else {
            return
        }
        self.scanner = nil
        waitingFolder = nil
        progress = result.progress
        (unreadableCount, privateCount, failedCount) = finished.unreadable
        hidesUnreadableNotice = false
        elapsed = Date.now.timeIntervalSince(started)

        let tree = finished.tree
        let oldPath = self.tree?.path(current)
        // Everything that refers to items by ID belongs to the old scan. Drop it in the same
        // step, before any view can look those IDs up in the new results.
        contents = nil
        largest = nil
        ideas = nil
        searchResult = nil
        hiddenSpace = nil
        backStack = []
        forwardStack = []
        selection = []
        hovered = nil
        // A rescan keeps the user where they were, if that folder still exists.
        current = oldPath.flatMap { tree.node(at: $0) }.flatMap { tree.isDirectory($0) ? $0 : nil } ?? FileTree.root
        changes.reset()
        let snapshot = TreeSnapshot(tree, scan: id)
        publish(snapshot)
        phase = .finished(result.outcome)
        if result.outcome == .complete {
            changes.scanFinished(snapshot, place: finishedPlace, drivePath: volume?.scanPath)
        }
        onTreeReplaced()
    }

    /// Reads the used space again, because it may have changed since the drive was listed.
    private nonisolated static func account(_ volume: Volume, in tree: inout FileTree) {
        let fresh = Volume(url: URL(filePath: volume.mountPath, directoryHint: .isDirectory)) ?? volume
        VolumeScan.account(for: fresh, in: &tree)
    }

    func cancelScan() {
        rescanner?.cancel()
        isRescanCancelled = true
        if let scanner {
            scanner.cancel()
        } else if isScanning {
            // Still opening the drive. The scan is dropped as soon as that returns.
            scanID = UUID()
            phase = phaseBeforeScan
        }
    }

    /// Reads one folder again and swaps it into the existing results.
    func rescan(_ node: NodeID) {
        if node == FileTree.root { return startScan() }
        Task { await rescanFolder(node) }
    }

    func rescanFolder(_ node: NodeID) async {
        guard let snapshot, !isScanning, !isRescanning, node != FileTree.root,
              snapshot.isCurrent(node, from: snapshot.scan)
        else { return }
        isRescanning = true
        isRescanCancelled = false
        removals.clear()
        defer {
            isRescanning = false
            rescanner = nil
        }
        let path = snapshot.tree.path(node), scan = snapshot.scan
        let made = await Task.detached { Self.makeScanner(volume: nil, path: path) }.value
        guard case let .success(scanner) = made else {
            notice = "Couldn't rescan that folder. It may have been moved or deleted."
            return
        }
        if isRescanCancelled { return }
        rescanner = scanner
        let result = await scanner.run()
        guard result.outcome == .complete else { return }
        let removals = removals
        let isDone = await changeTree { snapshot, tree in
            // Folder IDs survive changes within one scan, but not a whole new scan.
            guard snapshot.isCurrent(node, from: scan) else { return false }
            guard (try? tree.graft(result.tree, at: node)) != nil else { return false }
            removals.apply(to: &tree)
            return true
        }
        guard isDone else {
            notice = "That folder was replaced since the scan. Scan again to see the changes."
            return
        }
        onTreeReplaced()
    }

    func measureHidden(with helper: HelperClient) async {
        guard let snapshot, !isMeasuringHidden else { return }
        isMeasuringHidden = true
        defer { isMeasuringHidden = false }
        let paths = await inBackground { _ in snapshot.tree.unreadableFolders.map { snapshot.tree.path($0) } }
        // In portions the helper accepts. All of them have to work, or the sum would be a wrong one.
        var sizes: [FolderSize] = [], hasFailed = false
        for start in stride(from: 0, to: paths.count, by: 1000) where !hasFailed {
            let part = Array(paths[start ..< min(start + 1000, paths.count)])
            if let measured: [FolderSize] = try? await helper.run(.measure(paths: part)) {
                sizes += measured
            } else {
                hasFailed = true
            }
        }
        guard self.snapshot?.scan == snapshot.scan else { return }
        guard !hasFailed else {
            notice = "The helper couldn't measure those folders."
            return
        }
        hiddenSpace = HiddenSpace(
            size: sizes.reduce(0) { $0 + $1.allocated },
            largest: sizes.sorted { $0.allocated > $1.allocated }.prefix(5).filter { $0.allocated > 0 }.map { .init(
                path: $0.path,
                allocated: $0.allocated
            ) },
            stillUnreadable: sizes.reduce(0) { $0 + $1.unreadable }
        )
    }

    /// Takes items out of the results after they were moved, trashed or deleted, whichever scan
    /// they were chosen in. `released` is what permanent deletion took away from copies elsewhere.
    func remove(_ files: [FileItem], released: [FileSystemID: FileTree.ReleasedShares] = [:]) async {
        guard !files.isEmpty else { return }
        if isScanning || isRescanning { removals.add(files) }
        guard let tree else { return }
        let root = PathMapper.system.finderPath(tree.rootPath)
        let isRootGone = files.contains { file in
            let path = PathMapper.system.finderPath(file.path)
            return file.fileSystem == tree.fileSystem && (root == path || root.hasPrefix(path + "/"))
        }
        if isRootGone {
            scanID = UUID()
            snapshot = nil
            contents = nil
            phase = .failed("This folder was moved or removed.")
            return
        }
        _ = await changeTree { _, tree in
            let nodes = files.compactMap { tree.node(for: $0) }
            // A deleted link matters here even if it was outside this scan.
            let isShared = tree.release(released[tree.fileSystem] ?? .init())
            guard isShared || !nodes.isEmpty else { return false }
            tree.remove(nodes, released: false)
            return true
        }
    }

    /// Changes a copy of the tree in the background and swaps it in. Starts over if something else
    /// changed the tree meanwhile, so neither change is lost.
    private func changeTree(_ change: @escaping @Sendable (TreeSnapshot, inout FileTree) -> Bool) async -> Bool {
        while let snapshot {
            let start = revision
            // Without a complete scan there is nothing to compare the used space with.
            let volume = phase == .finished(.complete) ? volume : nil
            let changed = await Task.detached { () -> FileTree? in
                var tree = snapshot.tree
                guard change(snapshot, &tree) else { return nil }
                if let volume { Self.account(volume, in: &tree) }
                return tree
            }.value
            guard let changed else { return false }
            if revision == start {
                publish(TreeSnapshot(changed, scan: snapshot.scan))
                return true
            }
        }
        return false
    }

    private func publish(_ snapshot: TreeSnapshot) {
        self.snapshot = snapshot
        revision += 1
        ItemIcon.clearAppIcons()
        preview = nil
        changes.treeChanged(snapshot)
        let tree = snapshot.tree
        // Leave folders that no longer exist, and forget dead selections.
        while tree.isRemoved(current), let parent = tree.parent(current) {
            current = parent
        }
        backStack.removeAll(where: tree.isRemoved)
        forwardStack.removeAll(where: tree.isRemoved)
        selection = selection.filter { !tree.isRemoved($0) }
        largest?.removeAll(where: tree.isRemoved)
        hovered = nil
        refreshContents()
        findLargest()
        findIdeas()
        search()
    }

    // MARK: Finding

    private func search() {
        searchTask?.cancel()
        guard let snapshot, !searchText.trimmingCharacters(in: .whitespaces).isEmpty else {
            searchResult = nil
            return
        }
        let text = searchText, start = revision
        searchTask = Task {
            // Wait for a pause in typing.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let found = await inBackground { flag in snapshot.tree.search(text, isCancelled: { flag.isSet }) }
            if !Task.isCancelled, revision == start { searchResult = found }
        }
    }

    private func findLargest() {
        largestTask?.cancel()
        guard let snapshot else { return }
        let query = largestQuery, makeFilter = makeDisplayFilter, start = revision
        let priority: TaskPriority = tab == .largest ? .userInitiated : .utility
        largestTask = Task {
            let found = await inBackground(priority: priority) { flag in
                let isAllowed = makeFilter(snapshot.tree.rootPath)
                return snapshot.tree.largest(query) { isAllowed(snapshot.tree.path($0)) } isCancelled: { flag.isSet }
            }
            if !Task.isCancelled, revision == start { largest = found }
        }
    }

    private func findIdeas() {
        ideasTask?.cancel()
        guard let snapshot else { return }
        let makeFilter = makeDisplayFilter, start = revision
        let priority: TaskPriority = tab == .cleanup ? .userInitiated : .utility
        ideasTask = Task {
            let found = await inBackground(priority: priority) { _ in
                let isAllowed = makeFilter(snapshot.tree.rootPath)
                return CleanupIdea.find(in: snapshot.tree) { isAllowed(snapshot.tree.path($0)) }
            }
            if !Task.isCancelled, revision == start { ideas = found }
        }
    }

    // MARK: Moving around

    func open(_ node: NodeID) {
        guard let tree, node != current, tree.isDirectory(node), !tree.isRemoved(node) else { return }
        backStack.append(current)
        forwardStack = []
        show(node)
    }

    /// Opens the folder an item is in and selects the item.
    func reveal(_ node: NodeID) {
        guard let tree else { return }
        tab = .browse
        searchText = ""
        if let parent = tree.parent(node), parent != current {
            backStack.append(current)
            forwardStack = []
            show(parent)
        }
        selection = [node]
        // It may be too small to be among the rows shown at first.
        if let contents, contents.folder == current, contents.hiddenCount > 0, !contents.rows.contains(node) {
            showsAllRows = true
        }
    }

    var canGoUp: Bool {
        current != FileTree.root && tree != nil
    }

    func goUp() {
        guard let parent = tree?.parent(current) else { return }
        let child = current
        open(parent)
        selection = [child]
    }

    func goBack() {
        guard let previous = backStack.popLast() else { return }
        forwardStack.append(current)
        show(previous)
    }

    func goForward() {
        guard let next = forwardStack.popLast() else { return }
        backStack.append(current)
        show(next)
    }

    private func show(_ node: NodeID) {
        current = node
        selection = []
        hovered = nil
        if showsAllRows { showsAllRows = false } else { refreshContents() }
    }

    private func refreshContents() {
        contentsTask?.cancel()
        guard let snapshot else { return }
        let folder = current, showAll = showsAllRows, start = revision
        contentsTask = Task {
            let made = await inBackground { _ in
                FolderContents(tree: snapshot.tree, folder: folder, showAll: showAll)
            }
            guard !Task.isCancelled, revision == start, current == folder else { return }
            contents = made
            // Something selected from the chart that isn't among the first rows.
            if made.hiddenCount > 0, let node = selection.first, selection.count == 1,
               snapshot.tree.parent(node) == folder, !made.rows.contains(node)
            { showsAllRows = true }
        }
    }

    static func describe(_ error: ScanError) -> String {
        switch error {
        case let .cannotOpen(_, code) where code == EPERM || code == EACCES:
            "macOS didn't allow GGEZ System to read this. Give it Full Disk Access and try again."
        case let .cannotOpen(_, code) where code == ENOENT || code == ENXIO:
            "It isn't there any more. The drive may have been disconnected."
        case let .cannotOpen(_, code):
            "It couldn't be opened: \(String(cString: strerror(code)))."
        case .cannotPreventDownloads:
            "macOS didn't allow scanning without downloading iCloud files, so nothing was scanned."
        }
    }
}

nonisolated extension FileTree {
    /// The same item in this tree, matched by location, drive, ID and kind.
    func node(for file: FileItem) -> NodeID? {
        guard file.fileSystem == fileSystem, let node = node(atFinderPath: file.path),
              fileID(node) == file.fileID, kind(node) == file.kind
        else { return nil }
        return node
    }
}
