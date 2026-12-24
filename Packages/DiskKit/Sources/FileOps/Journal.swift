import Darwin
import DiskKit
import Foundation

/// Notes about folders the app creates while working, so nothing is lost if it is interrupted.
public struct Journal: Sendable {
    public struct Entry: Codable, Sendable, Identifiable, Equatable {
        public enum Purpose: String, Codable, Sendable {
            /// Holds the user's own item, set aside before deleting it.
            case deleting
            /// Holds an unfinished copy. The original is still in place.
            case copying
        }

        public var id: UUID
        public var purpose: Purpose
        /// The drive's permanent ID. Its mount path and system ID change when it's reconnected.
        var drive: String
        public var driveName: String
        /// Where the app's hidden folder is on that drive.
        var folder: String
        var folderID: UInt64
        public var itemName: String
        public var date: Date

        init(purpose: Purpose, id: UUID, folder: Descriptor, itemName: String) throws(OperationError) {
            self.id = id
            self.purpose = purpose
            self.itemName = itemName
            let place = try folder.place()
            drive = place.drive
            driveName = place.driveName
            self.folder = place.path
            folderID = try folder.info().st_ino
            date = .now
        }
    }

    /// Interrupted work whose folder was found.
    public struct Unfinished: Sendable, Identifiable, Equatable {
        public var entry: Entry
        /// The hidden folder's current location.
        public var folder: String

        public var id: UUID {
            entry.id
        }
    }

    public static let standardFolder = URL.applicationSupportDirectory.appending(path: "GGEZ Disk/Unfinished")

    let folder: URL

    public init(folder: URL = Journal.standardFolder) {
        self.folder = folder
    }

    /// Must be safely on disk before anything is moved: an unrecorded folder could be lost.
    func add(_ entry: Entry) throws(OperationError) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(entry)
            let file = try Descriptor(open(file(entry.id).path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600))
            let written = data.withUnsafeBytes { write(file.raw, $0.baseAddress, $0.count) }
            guard written == data.count, fcntl(file.raw, F_FULLFSYNC) != -1 else { throw OperationError.system(EIO) }
            let parent = try Descriptor.folder(Self.resolved(folder.path))
            guard fcntl(parent.raw, F_FULLFSYNC) != -1 else { throw OperationError.system(EIO) }
        } catch {
            remove(entry.id)
            throw .unsupported("GGEZ System couldn't save its safety notes, so nothing was changed.")
        }
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }

    private func file(_ id: UUID) -> URL {
        folder.appending(path: id.uuidString + ".json")
    }

    private static func resolved(_ path: String) -> String {
        guard let result = realpath(path, nil) else { return path }
        defer { free(result) }
        return String(cString: result)
    }

    /// Work that was interrupted, and work whose drive isn't connected right now.
    public func unfinished() -> (found: [Unfinished], waiting: [Entry]) {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        let entries = files.filter { $0.pathExtension == "json" }.compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
        }.sorted { $0.date < $1.date }
        guard !entries.isEmpty else { return ([], []) }
        let drives = SafetyPolicy.mountPoints().compactMap { mount -> (path: String, id: String)? in
            guard let root = try? Descriptor.folder(mount), let place = try? root.place() else { return nil }
            return (mount, place.drive)
        }
        var found: [Unfinished] = [], waiting: [Entry] = []
        for entry in entries {
            let places = drives.filter { $0.id == entry.drive }
            if places.isEmpty { waiting.append(entry) }
            for place in places {
                let work = Unfinished(entry: entry, folder: (place.path == "/" ? "" : place.path) + "/" + entry.folder)
                if (try? work.open()) != nil {
                    found.append(work)
                    break
                }
            }
        }
        return (found, waiting)
    }
}

extension Journal.Entry {
    static let deletingPrefix = ".ggez-staging-"
    static let copyingPrefix = ".ggez-partial-"

    static func folderName(_ purpose: Purpose, _ id: UUID) -> String {
        (purpose == .deleting ? deletingPrefix : copyingPrefix) + id.uuidString
    }
}

extension Journal.Unfinished {
    var folderName: String {
        Journal.Entry.folderName(entry.purpose, entry.id)
    }

    var parent: String {
        (folder as NSString).deletingLastPathComponent
    }

    /// Opens the folder, making sure it has our name and is the very one that was recorded.
    func open() throws(OperationError) -> Descriptor {
        guard (folder as NSString).lastPathComponent == folderName else { throw .missing }
        let descriptor = try Descriptor.folder(folder)
        guard try descriptor.info().st_ino == entry.folderID, try descriptor.place().drive == entry.drive
        else { throw .missing }
        return descriptor
    }
}

extension Descriptor {
    /// Where an open folder is right now, relative to its drive.
    func place() throws(OperationError) -> (drive: String, driveName: String, path: String) {
        var info = statfs()
        guard fstatfs(raw, &info) == 0 else { throw .from(errno: errno) }
        let mount = withUnsafeBytes(of: info.f_mntonname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        // /Volumes is redirected, so a drive's files have two spellings. One starts with the mount point.
        let paths = try [currentPath(), currentPath(F_GETPATH)]
        guard let path = paths.first(where: { $0 == mount || mount == "/" || $0.hasPrefix(mount + "/") })
        else { throw .changed }
        let relative = path == mount ? "" : String(path.dropFirst(mount == "/" ? 1 : mount.count + 1))
        let values = try? URL(filePath: mount).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey])
        let name = values?.volumeName ?? (mount as NSString).lastPathComponent
        return (values?.volumeUUIDString ?? "name:" + name, name, relative)
    }

    /// The path as the system knows it, whatever it was opened as.
    func currentPath(_ command: Int32 = F_GETPATH_NOFIRMLINK) throws(OperationError) -> String {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) + 1)
        guard fcntl(raw, command, &buffer) != -1 else { throw .from(errno: errno) }
        return String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
    }
}
