import Darwin
import DiskKit
@testable import FileOps
import Foundation
import Synchronization
import Testing

/// Every operation in these tests happens on the disk images from `scripts/make-fixture.sh`.
enum TestDrives {
    static let names = ["GGEZTest", "GGEZDest", "GGEZExfat", "GGEZHfs", "GGEZTiny"]
    static let areMounted = names.allSatisfy { FileManager.default.fileExists(atPath: "/Volumes/" + $0) }
    static let policy = SafetyPolicy(confinement: names.map { "/Volumes/" + $0 })
}

/// A scratch folder on a test drive, with its own journal.
final class Workspace {
    let root: String
    let journal: Journal
    private let journalFolder: URL
    private var trashed: [String] = []

    init(on drive: String = "GGEZDest") throws {
        root = "/Volumes/\(drive)/ops-\(UUID().uuidString.prefix(8))"
        journalFolder = FileManager.default.temporaryDirectory.appending(path: "ggez-journal-\(UUID().uuidString)")
        journal = Journal(folder: journalFolder)
        try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    }

    deinit {
        for path in trashed + [root] where path.hasPrefix("/Volumes/GGEZ") {
            chmod(path, 0o700)
            try? FileManager.default.removeItem(atPath: path)
        }
        try? FileManager.default.removeItem(at: journalFolder)
    }

    func path(_ relative: String) -> String {
        root + "/" + relative
    }

    @discardableResult
    func write(_ relative: String, _ content: Data) throws -> String {
        let path = path(relative)
        try FileManager.default.createDirectory(
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true,
        )
        try content.write(to: URL(filePath: path))
        return path
    }

    @discardableResult
    func write(_ relative: String, _ text: String = "hello") throws -> String {
        try write(relative, Data(text.utf8))
    }

    func random(_ relative: String, megabytes: Int) throws -> Data {
        let data = Data((0 ..< megabytes << 17).flatMap { _ in
            withUnsafeBytes(of: UInt64.random(in: .min ... .max), Array.init)
        })
        try write(relative, data)
        return data
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOfFile: path(relative), encoding: .utf8)
    }

    func exists(_ relative: String) -> Bool {
        var info = stat()
        return lstat(path(relative), &info) == 0
    }

    /// Everything here except what the tests put there on purpose.
    func names(_ relative: String = "") -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: path(relative))) ?? []).sorted()
    }

    /// The item as a scan would have recorded it.
    func item(_ relative: String) throws -> FileItem {
        let path = path(relative)
        var info = stat()
        try #require(lstat(path, &info) == 0)
        let kind: FileTree.Kind = switch info.st_mode & S_IFMT {
        case S_IFDIR: .directory
        case S_IFREG: .file
        case S_IFLNK: .symlink
        default: .other
        }
        let parent = try Descriptor.folder((path as NSString).deletingLastPathComponent)
        return try FileItem(path: path, fileSystem: parent.fileSystem(), fileID: info.st_ino, kind: kind)
    }

    func operations(
        _ hook: (@Sendable (FileOperations.Stage, String) -> Void)? = nil,
    ) -> FileOperations {
        FileOperations(policy: TestDrives.policy, journal: journal, hook: hook)
    }

    /// Runs `body` the first time `stage` is reached.
    func operations(
        at stage: FileOperations.Stage, _ body: @escaping @Sendable () -> Void,
    ) -> FileOperations {
        let once = Once()
        return operations { current, _ in
            if current == stage, !once.done.exchange(true, ordering: .relaxed) { body() }
        }
    }

    func clean(_ outcome: OperationResult.Outcome?) {
        switch outcome {
        case let .trashed(path), let .moved(_, path): trashed.append(path)
        default: break
        }
    }
}

private final class Once: Sendable {
    let done = Atomic<Bool>(false)
}

extension [OperationResult] {
    var error: OperationError? {
        if case let .failed(error) = first?.outcome { return error }
        return nil
    }
}
