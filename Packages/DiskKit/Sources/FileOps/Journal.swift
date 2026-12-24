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
        /// The hidden folder the app made.
        public var folder: String
        public var folderID: UInt64
        public var fileSystem: FileSystemID
        /// Where the item belongs.
        public var original: String
        public var date: Date

        public var name: String {
            (original as NSString).lastPathComponent
        }
    }

    public static let standardFolder = URL.applicationSupportDirectory.appending(path: "GGEZ Disk/Unfinished")

    let folder: URL

    public init(folder: URL = Journal.standardFolder) {
        self.folder = folder
    }

    /// Must succeed before anything is moved: an unrecorded folder could be lost.
    func add(_ entry: Entry) throws(OperationError) {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(entry).write(to: file(entry.id), options: .atomic)
        } catch {
            throw .unsupported("GGEZ Disk couldn't save its safety notes, so nothing was changed.")
        }
    }

    func remove(_ id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }

    private func file(_ id: UUID) -> URL {
        folder.appending(path: id.uuidString + ".json")
    }

    /// Work that was interrupted and still has its folder on a connected drive.
    public func unfinished() -> [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let entry = try? JSONDecoder().decode(Entry.self, from: data),
                  entry.isOurs
            else { return nil }
            return entry
        }.sorted { $0.date < $1.date }
    }
}

extension Journal.Entry {
    static let deletingPrefix = ".ggez-staging-"
    static let copyingPrefix = ".ggez-partial-"

    /// The folder is there, has our name, and is the very one that was recorded.
    var isOurs: Bool {
        let prefix = purpose == .deleting ? Self.deletingPrefix : Self.copyingPrefix
        guard (folder as NSString).lastPathComponent == prefix + id.uuidString,
              let descriptor = try? Descriptor.folder(folder),
              let info = try? descriptor.info(), let system = try? descriptor.fileSystem()
        else { return false }
        return info.st_ino == folderID && system == fileSystem
    }
}
