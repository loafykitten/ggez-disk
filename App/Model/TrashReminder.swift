import AppKit
import DiskKit
import FileOps
import Observation

/// Remembers what the app put in the Trash, so it can remind the user to empty it.
/// The space only comes back once they do.
@Observable
final class TrashReminder {
    nonisolated struct Item: Codable, Equatable {
        var path: String
        var fileID: UInt64
        /// The drive it's on, which may be unplugged and come back later.
        var mount: String
        var drive: String?
        /// As shown in the lists.
        var size: Int64
    }

    private nonisolated enum Certainty: Codable {
        case exact, atLeast, upTo
    }

    /// Things trashed together. What they free is only known for all of them together.
    private nonisolated struct Batch: Codable, Equatable {
        var items: [Item]
        var freed: Int64
        var certainty: Certainty

        /// Without some of its items, only a limit is known for the rest.
        mutating func keep(_ left: [Item]) {
            guard left.count < items.count else { return }
            items = left
            freed = min(freed, left.reduce(0) { $0 + $1.size })
            certainty = .upTo
        }
    }

    private static let key = "trashedBatches"
    private var batches: [Batch] = []
    @ObservationIgnored private var timer: Timer?

    init() {
        guard !LaunchOptions.current.isTestMode,
              let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode([Batch].self, from: data)
        else { return }
        batches = saved
        refresh()
    }

    var isVisible: Bool {
        !batches.isEmpty
    }

    var text: String {
        let count = batches.reduce(0) { $0 + $1.items.count }
        let freed = batches.reduce(0) { $0 + $1.freed }
        // Files that share storage with copies elsewhere may give nothing back.
        guard freed >= 1_000_000 else {
            return "\(count.counted("item")) from GGEZ Disk \(count == 1 ? "is" : "are") in the Trash."
        }
        let kinds = Set(batches.map(\.certainty))
        let amount = switch (kinds.contains(.atLeast), kinds.contains(.upTo)) {
        case (false, false): freed.formattedSize
        case (true, false): "At least \(freed.formattedSize)"
        case (false, true): "Up to \(freed.formattedSize)"
        case (true, true): "About \(freed.formattedSize)"
        }
        return "\(amount) is waiting in the Trash. Empty it to get the space back."
    }

    func add(_ results: [OperationResult], freeing estimate: FreedEstimate, sizes: [String: Int64]) {
        let paths = results.compactMap { result -> (String, FileItem)? in
            switch result.outcome {
            case let .trashed(path), let .moved(_, path): (path, result.item)
            default: nil
            }
        }
        guard !paths.isEmpty else { return }
        let batch = Batch(
            items: paths.map { path, file in
                let drive = Self.drive(of: path)
                return Item(
                    path: path, fileID: file.fileID, mount: drive.mount, drive: drive.id, size: sizes[file.path] ?? 0
                )
            },
            freed: estimate.isApproximate ? estimate.atMost : estimate.atLeast,
            certainty: estimate.isApproximate ? .upTo : estimate.isPrecise ? .exact : .atLeast
        )
        batches.append(batch)
        save()
        watch()
    }

    func dismiss() {
        batches = []
        save()
        watch()
    }

    /// Forgets items that are no longer in the Trash.
    func refresh() {
        let current = batches
        guard !current.isEmpty else { return }
        Task {
            let left = await Task.detached {
                current.compactMap { batch -> Batch? in
                    var batch = batch
                    batch.keep(batch.items.filter { !Self.isGone($0) })
                    return batch.items.isEmpty ? nil : batch
                }
            }.value
            guard batches == current else { return }
            if left != current {
                batches = left
                save()
            }
            watch()
        }
    }

    /// Only true when the drive is connected and the item is certainly not on it any more.
    private nonisolated static func isGone(_ item: Item) -> Bool {
        var info = stat()
        if lstat(item.path, &info) == 0 { return info.st_ino != item.fileID }
        guard errno == ENOENT else { return false }
        return drive(of: item.mount).id == item.drive
    }

    private nonisolated static func drive(of path: String) -> (mount: String, id: String?) {
        let folder = path.contains("/.Trash") ? (path as NSString).deletingLastPathComponent : path
        let values = try? URL(filePath: folder).resourceValues(forKeys: [.volumeURLKey, .volumeUUIDStringKey])
        return (values?.volume?.path(percentEncoded: false) ?? "/", values?.volumeUUIDString)
    }

    /// The Trash is emptied in Finder, which doesn't tell anyone, so look now and then.
    private func watch() {
        if batches.isEmpty {
            timer?.invalidate()
            timer = nil
        } else if timer == nil {
            timer = .scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    private func save() {
        guard !LaunchOptions.current.isTestMode else { return }
        UserDefaults.standard.set(try? JSONEncoder().encode(batches), forKey: Self.key)
    }

    static func openTrash() {
        NSWorkspace.shared.open(URL.trashDirectory)
    }
}
