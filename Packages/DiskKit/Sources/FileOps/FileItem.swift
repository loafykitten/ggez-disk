import CBulkScan
import Darwin
import DiskKit
import Foundation

/// An item as it was when it was scanned. Operations refuse to touch anything else.
public struct FileItem: Sendable, Equatable {
    public var path: String
    public var fileSystem: FileSystemID
    public var fileID: UInt64
    public var kind: FileTree.Kind

    public init(path: String, fileSystem: FileSystemID, fileID: UInt64, kind: FileTree.Kind) {
        self.path = path
        self.fileSystem = fileSystem
        self.fileID = fileID
        self.kind = kind
    }

    public init(tree: FileTree, node: NodeID) {
        self.init(
            path: tree.path(node), fileSystem: tree.fileSystem, fileID: tree.fileID(node), kind: tree.kind(node)
        )
    }

    public var name: String {
        (path as NSString).lastPathComponent
    }

    var parent: String {
        (path as NSString).deletingLastPathComponent
    }

    func matches(_ info: stat) -> Bool {
        let type = info.st_mode & S_IFMT
        let kindMatches = switch kind {
        case .directory: type == S_IFDIR
        case .file: type == S_IFREG
        case .symlink: type == S_IFLNK
        case .other: type != S_IFDIR && type != S_IFREG && type != S_IFLNK
        case .synthetic: false
        }
        return kindMatches && fileID != 0 && info.st_ino == fileID
    }

    func matches(_ entry: Listing.Entry) -> Bool {
        var info = stat()
        info.st_mode = entry.type
        info.st_ino = entry.fileID
        return matches(info)
    }
}

public enum OperationError: Error, Equatable, Sendable {
    case refused(Refusal)
    /// It isn't the item that was scanned, or its contents changed.
    case changed
    case missing
    case needsAdministrator
    case locked
    /// The app with this name has to be quit first.
    case appRunning(String)
    case notDownloaded
    case unreadable
    case noTrash
    case notEnoughSpace(needed: Int64, available: Int64)
    case unsupported(String)
    /// The copy didn't match the original. The original wasn't touched.
    case copyMismatch(String)
    /// Set aside but couldn't be put back. The path says where it is.
    case leftAside(String)
    /// Deleting stopped part-way. Some of the item is gone.
    case partlyDeleted(remaining: Int)
    case cancelled
    case system(Int32)

    public var message: String {
        switch self {
        case let .refused(refusal): refusal.message
        case .changed: "This changed since the scan. Rescan to continue."
        case .missing: "This isn't there any more."
        case .needsAdministrator: "This needs an administrator. You can remove it in Finder."
        case .locked: "This is locked, or has locked files inside. Unlock it in Finder first."
        case let .appRunning(name): "“\(name)” is open. Quit it first."
        case .notDownloaded: "Some of this is only in iCloud. Download it in Finder first."
        case .unreadable: "Some of this couldn't be read, so nothing was changed."
        case .noTrash: "This drive has no Trash."
        case let .notEnoughSpace(needed, available):
            "There isn't enough room: it needs \(Self.size(needed)), and \(Self.size(available)) is free."
        case let .unsupported(reason): reason
        case let .copyMismatch(name): "The copy of “\(name)” didn't match, so the original was left alone."
        case let .leftAside(path): "This couldn't be put back. It's safe here: \(path)"
        case let .partlyDeleted(remaining):
            "Only part of this could be deleted. \(remaining.formatted()) items were left and put back."
        case .cancelled: "Cancelled."
        case let .system(code): String(cString: strerror(code)) + "."
        }
    }

    private static func size(_ bytes: Int64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    static func from(errno code: Int32) -> OperationError {
        switch code {
        case ENOENT: .missing
        case EACCES, EPERM: .needsAdministrator
        case ELOOP: .changed
        case ENOSPC, EDQUOT: .notEnoughSpace(needed: 0, available: 0)
        default: .system(code)
        }
    }
}

/// A file descriptor that closes itself.
final class Descriptor {
    let raw: Int32

    init(_ raw: Int32) throws(OperationError) {
        guard raw >= 0 else { throw .from(errno: errno) }
        self.raw = raw
    }

    deinit {
        close(raw)
    }

    /// Opens a folder without following links anywhere in the path.
    static func folder(_ path: String) throws(OperationError) -> Descriptor {
        try Descriptor(ggez_open_directory(path))
    }

    func folder(_ name: String) throws(OperationError) -> Descriptor {
        try Descriptor(openat(raw, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
    }

    func info() throws(OperationError) -> stat {
        var info = stat()
        guard fstat(raw, &info) == 0 else { throw .from(errno: errno) }
        return info
    }

    func info(of name: String) throws(OperationError) -> stat {
        var info = stat()
        guard fstatat(raw, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw .from(errno: errno) }
        return info
    }

    func fileSystem() throws(OperationError) -> FileSystemID {
        var identity = ggez_identity()
        guard ggez_identify(raw, &identity) == 0 else { throw .from(errno: errno) }
        return FileSystemID(first: identity.fsid.0, second: identity.fsid.1)
    }

    func names() throws(OperationError) -> [String] {
        let copy = openat(raw, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { throw .from(errno: errno) }
        guard let stream = fdopendir(copy) else {
            let code = errno
            close(copy)
            throw .from(errno: code)
        }
        defer { closedir(stream) }
        var result: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0
                    .withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(validatingCString: $0)
                    }
            }
            // A name we can't write back exactly is one we can't act on safely.
            guard let name else { throw .unreadable }
            if name != ".", name != ".." { result.append(name) }
            errno = 0
        }
        guard errno == 0 else { throw .from(errno: errno) }
        return result
    }
}
