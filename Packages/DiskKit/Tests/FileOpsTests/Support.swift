import Darwin
import DiskKit
@testable import FileOps
import Foundation
import Synchronization
import Testing

/// Every operation in these tests happens on the disk images from `scripts/make-fixture.sh`.
enum TestDrives {
    static let names = ["GGEZTest", "GGEZDest", "GGEZExfat", "GGEZHfs", "GGEZTiny"]
    /// Real disk images at exactly these places, not folders or drives that happen to share the name.
    static let areMounted = names.allSatisfy { name in
        let volume = Volume(url: URL(filePath: "/Volumes/" + name, directoryHint: .isDirectory))
        return volume?.kind == .diskImage && volume?.mountPath == "/Volumes/" + name && volume?.name == name
    }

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
            lchmod(path, 0o700)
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
            atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true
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
        _ hook: (@Sendable (FileOperations.Stage, String) -> Void)? = nil
    ) -> FileOperations {
        FileOperations(policy: TestDrives.policy, journal: journal, hook: hook)
    }

    /// Runs `body` the first time `stage` is reached.
    func operations(
        at stage: FileOperations.Stage, _ body: @escaping @Sendable () -> Void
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

extension Workspace {
    /// A note about a folder, as if the app had stopped while using it.
    func note(_ purpose: Journal.Entry.Purpose, id: UUID, folder: String, item: String) throws -> Journal.Entry {
        let entry = try Journal.Entry(
            purpose: purpose, id: id, folder: Descriptor.folder(path(folder)), itemName: item
        )
        try journal.add(entry)
        return entry
    }
}

/// A small disk image that a test can eject and reconnect.
final class TemporaryDrive {
    let folder: URL
    private var device = ""

    init(megabytes: Int = 20) throws {
        folder = FileManager.default.temporaryDirectory.appending(path: "ggez-drive-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.run("create", "-quiet", "-size", "\(megabytes)m", "-fs", "APFS", "-volname", "GGEZTemporary", image)
    }

    private var image: String {
        folder.path + "/drive.dmg"
    }

    /// Returns where it was mounted.
    func connect(as name: String) throws -> String {
        let mount = folder.path + "/" + name
        try FileManager.default.createDirectory(atPath: mount, withIntermediateDirectories: true)
        let output = try Self.run("attach", "-nobrowse", "-mountpoint", mount, image)
        device = output.split(separator: "\n").first?.split(separator: " ").first.map(String.init) ?? ""
        guard let resolved = realpath(mount, nil) else { throw Failure("not mounted") }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    func eject() throws {
        guard !device.isEmpty else { return }
        try Self.run("detach", "-quiet", "-force", device)
        device = ""
    }

    deinit {
        try? eject()
        try? FileManager.default.removeItem(at: folder)
    }

    @discardableResult
    private static func run(_ arguments: String...) throws -> String {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw Failure("hdiutil \(arguments) failed") }
        return String(decoding: data, as: UTF8.self)
    }
}
