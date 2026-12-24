import Foundation
import HelperKit
import ProcessKit
import Synchronization
import SystemKit

/// Where the tools get their answers. There's a real one, and one with made-up data for tests and
/// screenshots.
nonisolated protocol SystemSource: Sendable {
    func openFiles(on mount: String) async -> Inspection<OpenFile>
    func deletedFiles() async -> Inspection<OpenFile>
    func listeners() async -> Inspection<ListeningPort>
    func details(of process: RunningProcess) async -> ProcessDetails
    func sleepBlockers() async -> [SleepBlocker]
    func processes(_ pids: [Int32]) async -> [RunningProcess]
    func usage() async -> Inspection<ProcessUsage>
    func power() async -> PowerSample?
    func startupItems() async -> [StartupItem]
    /// Nil without the helper.
    func backgroundItems() async -> [BackgroundItem]?
    func timeline() async -> [SystemEvent]
    func crashes() async -> [ProblemReport]
    func drives() async -> [PhysicalDrive]
    /// Nil if macOS couldn't say, which isn't the same as "none".
    func backup() async -> BackupState?
    func snapshots() async -> [LocalSnapshot]?
    func permissions() async -> Result<[PermissionGrant], Permissions.Problem>
    func apps() async -> [InstalledApp]
    func related(to app: InstalledApp) async -> [RelatedItem]
    func size(of path: String) async -> FolderSize
    func intelItems(in apps: [InstalledApp]) async -> [IntelItem]
}

nonisolated struct ProcessDetails: Hashable {
    var arguments: [String] = []
    var folder: String?
    /// Who started it, closest first.
    var ancestors: [String] = []
}

final nonisolated class LiveSource: SystemSource {
    let helper: HelperLink
    let storage: URL
    /// Reused across clicks in the Apps tool; cleared whenever the app list is reloaded.
    /// The number goes up with each reload, so one that was still being made can't come back after it.
    private let library = Mutex<(number: Int, index: AppInventory.LibraryIndex?)>((0, nil))

    /// Looking and saving are one step. Two at once could save the older look last.
    private let inventory = Mutex(())

    init(helper: HelperLink, storage: URL) {
        self.helper = helper
        self.storage = storage
    }

    /// The helper sees every process. Without it, or if it fails, the app looks itself.
    private func ask<Item: Codable & Sendable>(
        _ job: HelperJob, or local: @escaping @Sendable () -> Inspection<Item>
    ) async -> Inspection<Item> {
        if let answer: Inspection<Item> = try? await helper.client?.run(job) { return answer }
        return await inBackground { _ in local() }
    }

    func openFiles(on mount: String) async -> Inspection<OpenFile> {
        await ask(.openFiles(mount: mount)) { OpenFiles.on(mount) }
    }

    func deletedFiles() async -> Inspection<OpenFile> {
        await ask(.deletedFiles) { OpenFiles.deleted() }
    }

    func listeners() async -> Inspection<ListeningPort> {
        await ask(.listeners) { Ports.listening() }
    }

    func usage() async -> Inspection<ProcessUsage> {
        await ask(.usage) { Usage.all() }
    }

    func details(of process: RunningProcess) async -> ProcessDetails {
        await inBackground { _ in
            // Command lines can hold passwords, so only the user's own are read, and only shown here.
            var details = ProcessDetails(
                arguments: process.isMine ? ProcessList.arguments(of: process.pid) : [],
                folder: OpenFiles.workingFolder(of: process.pid)
            )
            var parent = process.parent
            while parent > 1, details.ancestors.count < 8, let next = ProcessList.process(parent) {
                details.ancestors.append(next.displayName)
                parent = next.parent
            }
            // The number may have gone to another program meanwhile. Better nothing than its details.
            guard let now = ProcessList.process(process.pid), now.started == process.started, now.path == process.path
            else { return ProcessDetails() }
            return details
        }
    }

    func sleepBlockers() async -> [SleepBlocker] {
        await inBackground { _ in SleepBlocker.current() }
    }

    func processes(_ pids: [Int32]) async -> [RunningProcess] {
        await inBackground { _ in Set(pids).compactMap(ProcessList.process) }
    }

    func power() async -> PowerSample? {
        guard let data: Data = try? await helper.client?.run(.power) else { return nil }
        return PowerSample(data)
    }

    func startupItems() async -> [StartupItem] {
        await StartupItems.current()
    }

    func backgroundItems() async -> [BackgroundItem]? {
        guard let data: Data = try? await helper.client?.run(.backgroundItems) else { return nil }
        return BackgroundItem.parse(String(decoding: data, as: UTF8.self))
    }

    func timeline() async -> [SystemEvent] {
        let store = InventoryStore(file: storage.appending(path: "Inventory.json"))
        return await inBackground { _ in
            let (startup, inventories) = self.inventory.withLock { _ in
                // Only the installed files are needed, not whether they're running or who signed them.
                // Looks for apps by itself: one that can't be read right now can still have startup items.
                let startup = StartupItems.installed()
                return (startup, store.add(Inventory(apps: AppInventory.apps(), startupItems: startup)))
            }
            return Timeline.events(
                inventories: inventories, startupItems: startup, installHistory: Timeline.installHistoryData(),
                homebrew: Timeline.homebrew(), settings: Timeline.settings()
            )
        }
    }

    func crashes() async -> [ProblemReport] {
        await inBackground { _ in CrashReports.all() }
    }

    func drives() async -> [PhysicalDrive] {
        await DriveHealth.drives()
    }

    func backup() async -> BackupState? {
        await DriveHealth.backup()
    }

    func snapshots() async -> [LocalSnapshot]? {
        await DriveHealth.snapshots()
    }

    func permissions() async -> Result<[PermissionGrant], Permissions.Problem> {
        await inBackground { _ in
            do throws(Permissions.Problem) { return try .success(Permissions.current()) } catch {
                return .failure(error)
            }
        }
    }

    func apps() async -> [InstalledApp] {
        library.withLock { $0 = ($0.number + 1, nil) }
        return await inBackground { _ in AppInventory.apps() }
    }

    func related(to app: InstalledApp) async -> [RelatedItem] {
        await inBackground { flag in
            let (number, known) = self.library.withLock { ($0.number, $0.index) }
            let index = known ?? AppInventory.LibraryIndex()
            if known == nil {
                self.library.withLock { if $0.number == number { $0.index = index } }
            }
            return index.related(to: app).map { item in
                var item = item
                let size = FolderSize.measure(item.path) { flag.isSet }
                (item.size, item.isIncomplete) = (size.allocated, size.unreadable > 0)
                return item
            }.sorted { $0.size > $1.size }
        }
    }

    func size(of path: String) async -> FolderSize {
        await inBackground(priority: .utility) { flag in FolderSize.measure(path) { flag.isSet } }
    }

    func intelItems(in apps: [InstalledApp]) async -> [IntelItem] {
        await inBackground(priority: .utility) { flag in AppInventory.intelItems(apps: apps) { flag.isSet } }
    }
}
