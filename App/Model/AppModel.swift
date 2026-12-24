import AppKit
import DiskKit
import Observation

/// What the sidebar can show.
enum Destination: Hashable {
    case disk(ScanTarget)
    case tool(Tool)
}

@Observable
final class AppModel {
    private(set) var volumes: [Volume] = []
    private(set) var folders: [ScanTarget] = []
    private(set) var sessions: [ScanTarget: ScanSession] = [:]
    private(set) var access = FileAccess.unknown
    var destination: Destination?
    let system = SystemModel()
    let trashReminder = TrashReminder()
    @ObservationIgnored private(set) lazy var basket = Basket(model: self)
    var showsAccessGuide = false

    /// The drive or folder on screen. Nil while a tool is.
    var selection: ScanTarget? {
        get { if case let .disk(target) = destination { target } else { nil } }
        set { destination = newValue.map(Destination.disk) }
    }

    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    func start() {
        guard observers.isEmpty else { return }
        watchDrives()
        access = FileAccess.current()
        if access == .denied, !UserDefaults.standard.bool(forKey: "skippedAccessGuide"),
           !LaunchOptions.current.isTestMode
        {
            showsAccessGuide = true
        }
        if let tool = LaunchOptions.current.tool {
            destination = .tool(tool)
        }
        Task {
            async let helperCheck: Void = system.helper.refresh()
            async let interruptedCheck: Void = basket.checkInterrupted()
            await refreshVolumes()
            if let tool = LaunchOptions.current.tool {
                if tool == .recorder, let seconds = LaunchOptions.current.recordingSeconds {
                    await helperCheck
                    await system.recorder.start()
                    let mine = system.recorder.started
                    try? await Task.sleep(for: .seconds(seconds))
                    // Someone may have stopped it and started another one meanwhile.
                    if system.recorder.started == mine { await system.recorder.stop() }
                }
            } else if let path = LaunchOptions.current.scanPath {
                let target = volumes.contains { $0.mountPath == path } ? ScanTarget.volume(path) : .folder(path)
                if case .folder = target { addFolder(path) }
                selection = target
                session(for: target).startScan()
            } else if destination == nil {
                selection = volumes.first.map { .volume($0.mountPath) }
            }
            _ = await (helperCheck, interruptedCheck)
        }
    }

    var currentSession: ScanSession? {
        selection.flatMap { sessions[$0] }
    }

    func volume(for target: ScanTarget) -> Volume? {
        guard case let .volume(path) = target else { return nil }
        return volumes.first { $0.mountPath == path }
    }

    func session(for target: ScanTarget) -> ScanSession {
        if let existing = sessions[target] { return existing }
        let session = ScanSession(target: target, volume: volume(for: target))
        let policy = basket.policy
        session.makeDisplayFilter = { root in
            let filter = policy.makeDisplayFilter(forRoot: root)
            return { filter.allows($0) }
        }
        session.onTreeReplaced = { [weak self] in self?.basket.refresh(target) }
        sessions[target] = session
        return session
    }

    // MARK: Folders

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Scan"
        panel.message = "Choose a folder to scan."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        scanFolder(url.path(percentEncoded: false))
    }

    func scanFolder(_ path: String) {
        let clean = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        // A drive picked in the panel is still a drive.
        if volumes.contains(where: { $0.mountPath == clean }) {
            selection = .volume(clean)
        } else {
            addFolder(clean)
            selection = .folder(clean)
        }
        if let selection { session(for: selection).startScan() }
    }

    private func addFolder(_ path: String) {
        let target = ScanTarget.folder(path)
        if !folders.contains(target) { folders.append(target) }
    }

    func forgetFolder(_ target: ScanTarget) {
        sessions[target]?.cancelScan()
        sessions[target] = nil
        folders.removeAll { $0 == target }
        basket.refresh(target)
        if selection == target { selection = volumes.first.map { .volume($0.mountPath) } }
    }

    // MARK: Drives

    func refreshVolumes() async {
        let found = await Task.detached { Volume.mounted() }.value
        volumes = found
        for (target, session) in sessions {
            guard let volume = volume(for: target) else { continue }
            if session.tree != nil, session.volume?.uuid != volume.uuid {
                // Another drive with the same name. The old results aren't about this one.
                session.cancelScan()
                sessions[target] = nil
                basket.refresh(target)
            } else {
                session.volume = volume
            }
        }
        if let selection, case .volume = selection, volume(for: selection) == nil, sessions[selection] == nil {
            self.selection = found.first.map { .volume($0.mountPath) }
        }
    }

    /// Items moved within or between scanned drives show up where they went.
    func showArrivals(in folder: String) async {
        for session in sessions.values {
            guard let tree = session.tree, let node = tree.node(atFinderPath: folder),
                  tree.fileSystem == Volume.fileSystem(at: folder)
            else { continue }
            if node == FileTree.root {
                session.notice = "Items were moved here. Scan again to see them."
            } else {
                await session.rescanFolder(node)
            }
        }
    }

    /// The drive was unplugged and connected again since it was scanned. macOS treats that as a new
    /// drive, so files have to be read again before anything can be done with them.
    func needsNewScan(_ session: ScanSession) -> Bool {
        guard let tree = session.tree, let volume = volume(for: session.target) else { return false }
        return volume.fileSystem != tree.fileSystem
    }

    func isConnected(_ target: ScanTarget) -> Bool {
        if case .volume = target { return volume(for: target) != nil }
        return true
    }

    /// Drives that are gone but still have results on screen.
    var disconnected: [ScanTarget] {
        sessions.keys.filter { !isConnected($0) }.sorted { $0.path < $1.path }
    }

    func refreshAccess() {
        access = FileAccess.current()
        if access == .granted { showsAccessGuide = false }
    }

    private func watchDrives() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [
            NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification,
            NSWorkspace.didRenameVolumeNotification,
        ] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    Task { await self.refreshVolumes() }
                }
            })
        }
        // Let go of a drive that is being ejected, or macOS says it's in use.
        observers.append(center.addObserver(
            forName: NSWorkspace.willUnmountNotification, object: nil, queue: .main
        ) { [weak self] note in
            let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
            MainActor.assumeIsolated {
                guard let self, let path = url?.path(percentEncoded: false) else { return }
                let mount = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
                for (target, session) in self.sessions
                    where target.path == mount || target.path.hasPrefix(mount + "/")
                {
                    session.cancelScan()
                }
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshAccess()
                self.trashReminder.refresh()
                Task {
                    await self.system.helper.refresh()
                    await self.refreshVolumes()
                    await self.basket.checkInterrupted()
                }
            }
        })
    }
}
