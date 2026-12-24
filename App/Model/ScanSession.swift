import DiskKit
import Foundation
import Observation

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
    init(_ tree: FileTree) {
        self.tree = tree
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
        case browse = "Browse", largest = "Largest", cleanup = "Cleanup"
        var id: Self {
            self
        }
    }

    let target: ScanTarget
    var volume: Volume?
    private(set) var phase = Phase.idle
    private(set) var progress = ScanProgress()
    private(set) var elapsed: TimeInterval = 0
    private(set) var snapshot: TreeSnapshot?
    /// Goes up every time the tree changes, so views and tasks can tell.
    private(set) var revision = 0
    /// The folder on screen. Follows `current` a moment later, once its chart is ready.
    private(set) var contents: FolderContents?
    private(set) var preview: (tree: TreeSnapshot, layout: SunburstLayout)?
    private(set) var isRescanning = false
    var notice: String?

    var tab = Tab.browse {
        didSet { if tab != oldValue { searchText = "" } }
    }

    var selection: Set<NodeID> = []
    var hovered: NodeID?
    var showsAllRows = false {
        didSet { refreshContents() }
    }

    private(set) var current = FileTree.root
    private(set) var backStack: [NodeID] = []
    private(set) var forwardStack: [NodeID] = []

    /// Called after a scan or rescan, when sizes and items may have changed.
    @ObservationIgnored var onTreeReplaced: () -> Void = {}

    // MARK: Finding

    var searchText = "" {
        didSet { if searchText != oldValue { search() } }
    }

    var isSearching = false
    private(set) var searchResult: SearchResult?
    var largestQuery = LargestQuery() {
        didSet { if largestQuery != oldValue { findLargest() } }
    }

    private(set) var largest: [NodeID]?
    private(set) var ideas: [CleanupIdea]?
    @ObservationIgnored var isAllowed: @Sendable (String) -> Bool = { _ in true }

    private var searchTask: Task<Void, Never>?
    private var largestTask: Task<Void, Never>?
    private var ideasTask: Task<Void, Never>?
    private var scanner: DiskScanner?
    private var contentsTask: Task<Void, Never>?

    init(target: ScanTarget, volume: Volume? = nil) {
        self.target = target
        self.volume = volume
    }

    var name: String {
        volume?.name ?? (PathMapper.system.finderPath(target.path) as NSString).lastPathComponent
    }

    var tree: FileTree? {
        snapshot?.tree
    }

    var isScanning: Bool {
        phase == .scanning
    }

    // MARK: Scanning

    func startScan() {
        guard !isScanning, !isRescanning else { return }
        let volume = volume
        let path = target.path
        phase = .scanning
        progress = ScanProgress()
        elapsed = 0
        preview = nil
        notice = nil
        Task {
            // Opening the starting folder can block on a slow drive.
            let made = await Task.detached { Self.makeScanner(volume: volume, path: path) }.value
            switch made {
            case let .failure(error):
                phase = .failed(Self.describe(error))
            case let .success(scanner):
                guard isScanning else { return }
                self.scanner = scanner
                await run(scanner, volume: volume)
                self.scanner = nil
            }
        }
    }

    private nonisolated static func makeScanner(volume: Volume?, path: String) -> Result<DiskScanner, ScanError> {
        do throws(ScanError) {
            if let volume { return try .success(VolumeScan.scanner(for: volume)) }
            return try .success(DiskScanner(path: path))
        } catch {
            return .failure(error)
        }
    }

    private func run(_ scanner: DiskScanner, volume: Volume?) async {
        let started = Date.now
        let ticker = Task {
            while !Task.isCancelled {
                let update = await Task.detached {
                    let tree = TreeSnapshot(scanner.preview())
                    return (scanner.progress, tree, SunburstLayout(tree: tree.tree, root: FileTree.root))
                }.value
                guard !Task.isCancelled else { return }
                progress = update.0
                preview = (update.1, update.2)
                elapsed = Date.now.timeIntervalSince(started)
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        var result = await scanner.run()
        ticker.cancel()
        if let volume, result.outcome == .complete {
            // Read the used space again: it may have changed since the drive was listed.
            result = await Task.detached { [result] in
                var result = result
                let fresh = Volume(url: URL(filePath: volume.mountPath, directoryHint: .isDirectory)) ?? volume
                VolumeScan.account(for: fresh, in: &result.tree)
                return result
            }.value
        }
        progress = result.progress
        elapsed = Date.now.timeIntervalSince(started)
        let oldPath = tree?.path(current)
        replaceTree(result.tree)
        // A rescan keeps the user where they were, if that folder still exists.
        current = oldPath.flatMap { result.tree.node(at: $0) } ?? FileTree.root
        backStack = []
        forwardStack = []
        selection = []
        hovered = nil
        phase = .finished(result.outcome)
        refreshContents()
        onTreeReplaced()
    }

    func cancelScan() {
        scanner?.cancel()
        if scanner == nil, isScanning { phase = .idle }
    }

    /// Reads one folder again and swaps it into the existing results.
    func rescan(_ node: NodeID) {
        guard let tree, !isScanning, !isRescanning else { return }
        if node == FileTree.root { return startScan() }
        isRescanning = true
        let path = tree.path(node)
        Task {
            defer { isRescanning = false }
            let fresh = await Task.detached { () -> FileTree? in
                guard let result = try? DiskScanner(path: path).runBlocking(), result.outcome == .complete
                else { return nil }
                return result.tree
            }.value
            guard let fresh else {
                notice = "Couldn't rescan that folder. It may have been moved or deleted."
                return
            }
            let isDone = await changeTree { tree in
                (try? tree.graft(fresh, at: node)) != nil
            }
            guard isDone else {
                notice = "That folder was replaced since the scan. Scan the drive again to see the changes."
                return
            }
            settle()
            onTreeReplaced()
        }
    }

    /// Takes items out of the results after they were moved, trashed or deleted.
    func removeFromTree(_ nodes: [NodeID], released: Bool) async {
        guard !nodes.isEmpty else { return }
        let isDone = await changeTree { tree in
            tree.remove(nodes, released: released)
            return true
        }
        if isDone { settle() }
    }

    /// Changes a copy of the tree in the background and swaps it in. Starts over if something else
    /// changed the tree meanwhile, so neither change is lost.
    private func changeTree(_ change: @escaping @Sendable (inout FileTree) -> Bool) async -> Bool {
        while let snapshot {
            let start = revision
            let changed = await Task.detached { () -> FileTree? in
                var tree = snapshot.tree
                return change(&tree) ? tree : nil
            }.value
            guard let changed else { return false }
            if revision == start {
                replaceTree(changed)
                return true
            }
        }
        return false
    }

    private func replaceTree(_ tree: FileTree) {
        snapshot = TreeSnapshot(tree)
        revision += 1
        preview = nil
        findLargest()
        findIdeas()
        search()
    }

    private func search() {
        searchTask?.cancel()
        guard let snapshot, !searchText.trimmingCharacters(in: .whitespaces).isEmpty else {
            searchResult = nil
            return
        }
        let text = searchText
        searchTask = Task {
            // Wait for a pause in typing.
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let found = await Task.detached { snapshot.tree.search(text) }.value
            if !Task.isCancelled { searchResult = found }
        }
    }

    private func findLargest() {
        largestTask?.cancel()
        guard let snapshot else { return }
        let query = largestQuery, isAllowed = isAllowed
        largestTask = Task {
            let found = await Task.detached {
                snapshot.tree.largest(query) { isAllowed(snapshot.tree.path($0)) }
            }.value
            if !Task.isCancelled { largest = found }
        }
    }

    private func findIdeas() {
        ideasTask?.cancel()
        guard let snapshot else { return }
        let isAllowed = isAllowed
        ideasTask = Task {
            let found = await Task.detached {
                CleanupIdea.find(in: snapshot.tree) { isAllowed(snapshot.tree.path($0)) }
            }.value
            if !Task.isCancelled { ideas = found }
        }
    }

    /// After the tree changed: leave folders that no longer exist and forget dead selections.
    private func settle() {
        guard let tree else { return }
        while tree.isRemoved(current), let parent = tree.parent(current) {
            current = parent
        }
        backStack.removeAll(where: tree.isRemoved)
        forwardStack.removeAll(where: tree.isRemoved)
        selection = selection.filter { !tree.isRemoved($0) }
        hovered = nil
        refreshContents()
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
        if let parent = tree.parent(node), parent != current {
            backStack.append(current)
            forwardStack = []
            show(parent)
        }
        selection = [node]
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
        guard let snapshot else { return }
        let folder = current, showAll = showsAllRows, revision = revision
        contentsTask?.cancel()
        contentsTask = Task {
            let made = await Task.detached {
                FolderContents(tree: snapshot.tree, folder: folder, showAll: showAll)
            }.value
            guard !Task.isCancelled, self.revision == revision, current == folder else { return }
            contents = made
        }
    }

    static func describe(_ error: ScanError) -> String {
        switch error {
        case let .cannotOpen(_, code) where code == EPERM || code == EACCES:
            "macOS didn't allow GGEZ Disk to read this. Give it Full Disk Access and try again."
        case let .cannotOpen(_, code) where code == ENOENT || code == ENXIO:
            "It isn't there any more. The drive may have been disconnected."
        case let .cannotOpen(_, code):
            "It couldn't be opened: \(String(cString: strerror(code)))."
        case .cannotPreventDownloads:
            "macOS didn't allow scanning without downloading iCloud files, so nothing was scanned."
        }
    }
}
