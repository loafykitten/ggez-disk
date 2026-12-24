import AppKit
import Darwin
import DiskKit
import Foundation
import Synchronization

public struct OperationProgress: Sendable, Equatable {
    public enum Phase: Sendable {
        case preparing, copying, verifying, finishing, deleting, trashing
    }

    public var phase = Phase.preparing
    public var name = ""
    public var itemsDone = 0
    public var itemsTotal = 0
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64 = 0

    public init() {}

    public var fraction: Double? {
        if bytesTotal > 0 { return min(1, Double(bytesDone) / Double(bytesTotal)) }
        return itemsTotal > 0 ? min(1, Double(itemsDone) / Double(itemsTotal)) : nil
    }
}

public struct OperationResult: Sendable {
    public enum Outcome: Sendable, Equatable {
        case trashed(at: String)
        case deleted
        /// Renamed on the same drive, which frees no space.
        case movedOnSameDrive(to: String)
        /// Copied to another drive and the original put in the Trash.
        case moved(to: String, trashedAt: String)
        /// Copied safely, but the original is still where it was.
        case copied(to: String, originalKeptBecause: String)
        case failed(OperationError)
    }

    public var item: FileItem
    public var outcome: Outcome

    /// The item is no longer at its old location.
    public var isGone: Bool {
        switch outcome {
        case .trashed, .deleted, .movedOnSameDrive, .moved: true
        case .copied, .failed: false
        }
    }
}

/// The only code in the app that changes the file system.
///
/// macOS has no way to say "remove this, but only if it's still the same file". So items are
/// checked, then either put in the Trash, where they can be recovered, or moved aside, checked
/// again where nothing else is looking, and only then deleted.
public final class FileOperations: Sendable {
    /// Points where tests interfere, to prove that a badly timed change does no harm.
    enum Stage: Equatable {
        case checked, setAside, verifiedAside, deletedOne, copied, published, beforeTrashingSource
        case committing
    }

    let policy: SafetyPolicy
    let journal: Journal
    let hook: (@Sendable (Stage, String) -> Void)?
    private let cancelled = Atomic<Bool>(false)
    private let report: @Sendable (OperationProgress) -> Void
    let progress = Mutex(OperationProgress())
    /// Files whose "changed" time was updated by this operation.
    private let touchedFiles = Mutex<Set<UInt64>>([])
    /// Where the apps that are open right now are.
    private let runningApps: @Sendable () -> [String]

    public convenience init(
        policy: SafetyPolicy, journal: Journal = Journal(),
        report: @escaping @Sendable (OperationProgress) -> Void = { _ in }
    ) {
        self.init(policy: policy, journal: journal, report: report, hook: nil)
    }

    init(
        policy: SafetyPolicy, journal: Journal, report: @escaping @Sendable (OperationProgress) -> Void = { _ in },
        runningApps: @escaping @Sendable () -> [String] = {
            NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path }
        },
        hook: (@Sendable (Stage, String) -> Void)?
    ) {
        self.runningApps = runningApps
        self.policy = policy
        self.journal = journal
        self.report = report
        self.hook = hook
    }

    /// Stops at the next safe point. Whatever is half-done is undone.
    public func cancel() {
        cancelled.store(true, ordering: .relaxed)
    }

    public var wasCancelled: Bool {
        isCancelled
    }

    var isCancelled: Bool {
        cancelled.load(ordering: .relaxed)
    }

    func update(_ change: (inout OperationProgress) -> Void) {
        report(progress.withLock { progress in
            change(&progress)
            return progress
        })
    }

    /// Folder trees can be deep, and each level needs stack space and an open descriptor.
    public static func onWorkerThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            let thread = Thread {
                var limit = rlimit()
                if getrlimit(RLIMIT_NOFILE, &limit) == 0, limit.rlim_cur < 10240 {
                    limit.rlim_cur = min(10240, limit.rlim_max)
                    setrlimit(RLIMIT_NOFILE, &limit)
                }
                continuation.resume(returning: body())
            }
            thread.stackSize = 64 << 20
            thread.qualityOfService = .userInitiated
            thread.start()
        }
    }

    // MARK: Checking

    var touched: Set<UInt64> {
        touchedFiles.withLock(\.self)
    }

    func touch(_ fileID: UInt64) {
        _ = touchedFiles.withLock { $0.insert(fileID) }
    }

    /// Removing an open app, or a folder with one in it, could make it crash with unsaved work.
    private func refuseRunningApps(in path: String) throws(OperationError) {
        func spelling(_ path: String) -> String {
            PathMapper.system.finderPath(path).precomposedStringWithCanonicalMapping.lowercased()
        }
        let item = spelling(path)
        for app in runningApps() {
            let place = spelling(app)
            if place == item || place.hasPrefix(item + "/") || item.hasPrefix(place + "/") {
                throw .appRunning(((app as NSString).lastPathComponent as NSString).deletingPathExtension)
            }
        }
    }

    /// Opens the item's folder and makes sure the item in it is the one that was scanned.
    func locate(_ item: FileItem) throws(OperationError) -> Descriptor {
        if let refusal = policy.refusal(for: item.path) { throw .refused(refusal) }
        try refuseRunningApps(in: item.path)
        let parent = try Descriptor.folder(item.parent)
        guard try parent.fileSystem() == item.fileSystem else { throw .changed }
        guard try item.matches(parent.info(of: item.name)) else { throw .changed }
        return parent
    }

    /// Items inside another selected item go along with it.
    static func withoutNested(_ items: [FileItem]) -> [FileItem] {
        let spelling = PathMapper.system.finderPath
        let paths = Set(items.map { spelling($0.path) })
        var seen: Set<String> = []
        return items.filter { item in
            let path = spelling(item.path)
            var parent = (path as NSString).deletingLastPathComponent
            while parent.count > 1 {
                if paths.contains(parent) { return false }
                parent = (parent as NSString).deletingLastPathComponent
            }
            return seen.insert(path).inserted
        }
    }

    private func forEach(
        _ items: [FileItem], phase: OperationProgress.Phase,
        _ body: (FileItem) throws(OperationError) -> OperationResult.Outcome
    ) -> [OperationResult] {
        update {
            $0.phase = phase
            $0.itemsTotal = items.count
        }
        return items.map { item in
            defer { update { $0.itemsDone += 1 } }
            if isCancelled { return OperationResult(item: item, outcome: .failed(.cancelled)) }
            update { $0.name = item.name }
            do throws(OperationError) {
                return try OperationResult(item: item, outcome: body(item))
            } catch {
                return OperationResult(item: item, outcome: .failed(error))
            }
        }
    }

    // MARK: Trash

    public func trash(_ items: [FileItem]) -> [OperationResult] {
        forEach(Self.withoutNested(items), phase: .trashing) { item throws(OperationError) in
            let parent = try locate(item)
            let info = try parent.info(of: item.name)
            guard info.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE | SF_RESTRICTED) == 0 else { throw .locked }
            hook?(.checked, item.path)
            return try .trashed(at: putInTrash(item, in: parent))
        }
    }

    /// `trashItem` only takes a path, so something could be swapped in just before it runs. The
    /// Trash is recoverable, and the result is checked and put back if it's the wrong thing.
    func putInTrash(_ item: FileItem, in parent: Descriptor) throws(OperationError) -> String {
        // The folder that was checked must still be the one the path leads to.
        let place = try PathMapper.system.finderPath(parent.currentPath())
        guard try item.matches(parent.info(of: item.name)) else { throw .changed }
        let source = place + "/" + item.name
        guard source == PathMapper.system.finderPath(item.path) else { throw .changed }
        var result: NSURL?
        do {
            try FileManager.default.trashItem(at: URL(filePath: source), resultingItemURL: &result)
        } catch {
            throw Self.trashError(error as NSError)
        }
        guard let trashed = result?.path else { throw .noTrash }
        var info = stat()
        let system = Volume.fileSystem(at: (trashed as NSString).deletingLastPathComponent)
        guard lstat(trashed, &info) == 0, item.matches(info), system == item.fileSystem else {
            // Not what the user chose. Put it back where it was, without replacing anything.
            if renamex_np(trashed, source, UInt32(RENAME_EXCL)) != 0 { throw .leftAside(trashed) }
            throw .changed
        }
        return trashed
    }

    private static func trashError(_ error: NSError) -> OperationError {
        if error.domain == NSCocoaErrorDomain {
            switch CocoaError.Code(rawValue: error.code) {
            case .featureUnsupported: return .noTrash
            case .fileNoSuchFile, .fileReadNoSuchFile: return .missing
            case .fileWriteNoPermission, .fileReadNoPermission: return .needsAdministrator
            case .fileWriteOutOfSpace: return .notEnoughSpace(needed: 0, available: 0)
            default: break
            }
        }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError, underlying.domain == NSPOSIXErrorDomain {
            return .from(errno: Int32(underlying.code))
        }
        return .unsupported(error.localizedDescription)
    }
}
