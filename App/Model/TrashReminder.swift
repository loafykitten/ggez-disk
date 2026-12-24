import AppKit
import DiskKit
import FileOps
import Observation

/// Remembers what the app put in the Trash, so it can remind the user to empty it.
/// The space only comes back once they do.
@Observable
final class TrashReminder {
    private struct Entry: Codable, Equatable {
        var path: String
        var fileID: UInt64
        var size: Int64
    }

    private static let key = "trashedItems"
    private var entries: [Entry] = []
    private(set) var isDismissed = false
    @ObservationIgnored private var timer: Timer?

    init() {
        guard !LaunchOptions.current.isTestMode,
              let data = UserDefaults.standard.data(forKey: Self.key),
              let saved = try? JSONDecoder().decode([Entry].self, from: data)
        else { return }
        entries = saved
        refresh()
    }

    var isVisible: Bool {
        !entries.isEmpty && !isDismissed
    }

    var itemCount: Int {
        entries.count
    }

    /// Space waiting, as shown in the lists.
    var size: Int64 {
        entries.reduce(0) { $0 + $1.size }
    }

    func add(_ results: [OperationResult], sizes: [String: Int64]) {
        for result in results {
            let path: String
            switch result.outcome {
            case let .trashed(at): path = at
            case let .moved(_, trashedAt): path = trashedAt
            default: continue
            }
            entries.append(Entry(path: path, fileID: result.item.fileID, size: sizes[result.item.path] ?? 0))
        }
        isDismissed = false
        save()
        startWatching()
    }

    func dismiss() {
        isDismissed = true
        entries = []
        save()
    }

    /// Forgets items that are no longer in the Trash.
    func refresh() {
        let current = entries
        Task {
            let left = await Task.detached {
                current.filter { entry in
                    var info = stat()
                    return lstat(entry.path, &info) == 0 && info.st_ino == entry.fileID
                }
            }.value
            guard entries == current else { return }
            entries = left
            save()
            startWatching()
        }
    }

    /// The Trash is emptied in Finder, which doesn't tell anyone, so look now and then.
    private func startWatching() {
        if entries.isEmpty {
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
        UserDefaults.standard.set(try? JSONEncoder().encode(entries), forKey: Self.key)
    }

    static func openTrash() {
        NSWorkspace.shared.open(URL.trashDirectory)
    }
}
