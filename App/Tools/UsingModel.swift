import DiskKit
import Foundation
import Observation
import ProcessKit
import SystemActions
import SystemKit

@Observable
final class UsingModel {
    enum Question: String, CaseIterable, Identifiable {
        case drive = "Drive", space = "Deleted Files", port = "Ports", sleep = "Sleep"

        init?(option: String?) {
            switch option {
            case "drive": self = .drive
            case "space": self = .space
            case "port": self = .port
            case "sleep": self = .sleep
            default: return nil
            }
        }

        var id: Self {
            self
        }
    }

    /// An app with its processes, and what they hold.
    struct Holder: Identifiable {
        var id: String
        var name: String
        var processes: [RunningProcess]
        var files: [OpenFile] = []
        var ports: [ListeningPort] = []
        var size: Int64 = 0
        var distinctFiles = 0
    }

    struct PortRow: Identifiable {
        var holder: Holder
        var port: UInt16
        var transport: ListeningPort.Transport
        var isLocalOnly: Bool
        var addresses: [String]
        var process: RunningProcess?
        var id: String {
            "\(holder.id):\(port):\(transport.rawValue):\(process?.pid ?? 0)"
        }
    }

    struct SleepGroup: Identifiable {
        var id: String
        var blockers: [Blocker]
    }

    struct Blocker: Identifiable {
        var blocker: SleepBlocker
        var process: RunningProcess?
        var id: String {
            "\(blocker.id):\(blocker.pid)"
        }
    }

    var question = Question.drive {
        didSet { if question != oldValue { message = nil } }
    }

    private(set) var drive: String?
    @ObservationIgnored private var driveSystem: FileSystemID?
    @ObservationIgnored private var ejectedSystem: FileSystemID?
    /// Goes up with every choice. Each one needs a fresh look, even at the same place.
    private(set) var choices = 0
    var portFilter = "" {
        didSet { if portFilter != oldValue { updatePortRows() } }
    }

    var showsUDP = false {
        didSet { if showsUDP != oldValue { updatePortRows() } }
    }

    private(set) var holders: [Question: [Holder]] = [:] {
        didSet { updatePortRows() }
    }

    private(set) var portRows: [PortRow] = []
    private(set) var blockers: [Blocker]? {
        didSet { updateSleepGroups() }
    }

    private(set) var sleepGroups: [SleepGroup] = []
    private(set) var hiddenProcesses = 0
    private(set) var couldNotLook = false
    private(set) var isLoading = false
    private(set) var isEjecting = false
    var message: String?
    /// Named by macOS when it refused to eject.
    private(set) var namedBlocker: Int32?
    private(set) var ejected: String?

    @ObservationIgnored private unowned let system: SystemModel
    @ObservationIgnored private var latest = 0

    init(system: SystemModel) {
        self.system = system
        if let wanted = Question(option: LaunchOptions.current.question) { question = wanted }
    }

    func load() async {
        latest += 1
        let number = latest, question = question
        isLoading = true
        defer { if number == latest { isLoading = false } }
        switch question {
        case .drive:
            guard let drive else {
                holders[.drive] = []
                return
            }
            let found = await system.source.openFiles(on: drive)
            guard number == latest else { return }
            holders[.drive] = Self.group(found.processes, files: found.items)
            couldNotLook = found.hasFailed
            hiddenProcesses = found.hiddenProcesses
        case .space:
            let found = await system.source.deletedFiles()
            guard number == latest else { return }
            holders[.space] = Self.group(found.processes, files: found.items).filter { $0.size > 0 }
            hiddenProcesses = found.hiddenProcesses
        case .port:
            let found = await system.source.listeners()
            guard number == latest else { return }
            holders[.port] = Self.group(found.processes, ports: found.items)
            hiddenProcesses = found.hiddenProcesses
        case .sleep:
            let found = await system.source.sleepBlockers()
            let processes = await system.source.processes(found.map(\.pid))
            guard number == latest else { return }
            let byID = Dictionary(processes.map { ($0.pid, $0) }) { first, _ in first }
            blockers = found.map { Blocker(blocker: $0, process: byID[$0.pid]) }
            hiddenProcesses = 0
        }
    }

    /// Clears what belongs to another drive before looking at a new one.
    func choose(_ mount: String?, system: FileSystemID?) {
        // Another drive in the same place is another drive.
        guard mount != drive || system != driveSystem else { return }
        // Still on the list for a moment after it was ejected.
        if let system, system == ejectedSystem { return }
        (drive, driveSystem) = (mount, system)
        choices += 1
        holders[.drive] = nil
        message = nil
        namedBlocker = nil
        ejected = nil
    }

    func eject(_ volume: Volume) async {
        guard !isEjecting else { return }
        isEjecting = true
        message = nil
        namedBlocker = nil
        defer { isEjecting = false }
        do throws(ActionError) {
            let identity = SystemActions.DriveIdentity(
                first: volume.fileSystem.first, second: volume.fileSystem.second
            )
            try await system.actions.eject(volume.mountPath, expected: identity)
            (ejected, ejectedSystem) = (volume.name, volume.fileSystem)
            if drive == volume.mountPath {
                (drive, driveSystem) = (nil, nil)
                holders[.drive] = nil
            }
        } catch {
            message = "\(volume.name): \(error.message)"
            if drive == volume.mountPath { namedBlocker = error.blocker }
            await load()
        }
    }

    func didQuit(_ problem: String?) {
        message = problem
        Task {
            // Give it a moment to put its things away.
            try? await Task.sleep(for: .seconds(1))
            await load()
        }
    }

    private static func group(
        _ processes: [RunningProcess], files: [OpenFile] = [], ports: [ListeningPort] = []
    ) -> [Holder] {
        var holders: [String: Holder] = [:], owner: [Int32: String] = [:]
        for process in processes {
            // Two command-line programs with the same name are still two programs.
            let id = process.appPath ?? "\(process.pid)"
            owner[process.pid] = id
            holders[id, default: Holder(id: id, name: process.displayName, processes: [])].processes.append(process)
        }
        for file in files {
            owner[file.pid].map { holders[$0]?.files.append(file) }
        }
        for port in ports {
            owner[port.pid].map { holders[$0]?.ports.append(port) }
        }
        for id in holders.keys {
            // The same file, open twice, takes its space once.
            var seen: Set<FileKey> = [], size: Int64 = 0
            let files = holders[id]?.files ?? []
            for file in files where seen.insert(FileKey(device: file.device, fileID: file.fileID)).inserted {
                size += file.allocated
            }
            holders[id]?.size = size
            holders[id]?.distinctFiles = seen.count
            holders[id]?.files = files.sorted { ($0.allocated, $1.path) > ($1.allocated, $0.path) }
            holders[id]?.ports.sort { ($0.port, $0.address) < ($1.port, $1.address) }
        }
        return holders.values.sorted { left, right in
            if left.size != right.size { return left.size > right.size }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }
    }

    private struct FileKey: Hashable {
        var device: Int32
        var fileID: UInt64
    }

    private func updatePortRows() {
        let filter = portFilter.trimmingCharacters(in: .whitespaces)
        portRows = (holders[.port] ?? []).flatMap { holder in
            Dictionary(grouping: holder.ports) { "\($0.port):\($0.transport.rawValue):\($0.pid)" }.values
                .compactMap { ports -> PortRow? in
                    guard let first = ports.first else { return nil }
                    return PortRow(
                        holder: holder, port: first.port, transport: first.transport,
                        isLocalOnly: ports.allSatisfy(\.isLocalOnly),
                        addresses: ports.map { $0.address.isEmpty ? "every address" : $0.address }.sorted(),
                        process: holder.processes.first { $0.pid == first.pid }
                    )
                }
        }
        .filter { row in
            (showsUDP || row.transport == .tcp)
                && (filter.isEmpty || String(row.port).hasPrefix(filter)
                    || row.holder.name.localizedCaseInsensitiveContains(filter))
        }
        .sorted { ($0.port, $0.id) < ($1.port, $1.id) }
    }

    private func updateSleepGroups() {
        guard let blockers else {
            sleepGroups = []
            return
        }
        let groups = Dictionary(grouping: blockers) { entry in
            // Two command-line programs with the same name are still two programs.
            entry.process?.appPath ?? "\(entry.blocker.pid)"
        }.map { SleepGroup(id: $0.key, blockers: $0.value) }
        sleepGroups = groups.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }
}
