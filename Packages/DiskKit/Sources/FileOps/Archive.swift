import CryptoKit
import Darwin
import DiskKit
import Foundation
import Synchronization

/// A folder whose contents are remembered, to find out later whether they're still intact.
public struct Archive: Codable, Sendable, Identifiable, Hashable {
    public var id: UUID
    public var name: String
    /// Where it was, the way Finder shows it.
    public var path: String
    /// The drive's permanent ID and the place on it, so the folder is found even if the drive's name
    /// changed, and another drive with the same name isn't mistaken for it.
    public var drive: String?
    public var placeOnDrive: String
    public var remembered: Date
    public var checked: Date?
    public var fileCount: Int
    public var size: Int64
    /// How the last check went.
    public var wasIntact: Bool?
    /// Files that were there at the last check but not when it was remembered.
    public private(set) var added: Int?
    /// Names the file with the checksums. A new one for every time the folder is remembered, so a
    /// half-finished renewal can't leave old facts beside new checksums.
    var recordsID: UUID?

    public init(
        id: UUID = UUID(), name: String, path: String, drive: String?, placeOnDrive: String, remembered: Date,
        checked: Date? = nil, fileCount: Int, size: Int64, wasIntact: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.path = path
        self.drive = drive
        self.placeOnDrive = placeOnDrive
        self.remembered = remembered
        self.checked = checked
        self.fileCount = fileCount
        self.size = size
        self.wasIntact = wasIntact
    }

    mutating func noteAdded(_ count: Int) {
        added = count
    }

    /// Where it is now. Nil if its drive isn't connected. Can wait for a slow drive, so not on the
    /// main thread.
    public func currentPath(volumes: [Volume]) -> String? {
        guard let drive else { return FileManager.default.fileExists(atPath: path) ? path : nil }
        // Shares on a network have no ID of their own, but are known by their server and name.
        guard let volume = volumes.first(where: { ($0.uuid ?? Volume.permanentID(at: $0.mountPath)) == drive })
        else { return nil }
        return volume.mountPath == "/" ? path : volume.mountPath + (placeOnDrive.isEmpty ? "" : "/" + placeOnDrive)
    }
}

public struct ArchiveReport: Sendable, Equatable {
    public struct Problem: Sendable, Equatable, Identifiable {
        public enum Kind: Sendable, CaseIterable {
            /// Same size and date, other contents. Nobody edits a file like that.
            case damaged
            case missing
            case unreadable
            /// Another date or size: most likely changed on purpose.
            case edited
        }

        public var path: String
        public var kind: Kind

        public init(path: String, kind: Kind) {
            self.path = path
            self.kind = kind
        }

        public var id: String {
            path
        }
    }

    public var problems: [Problem] = []
    public var intact = 0
    public var added = 0
    public var wasCancelled = false

    public init(problems: [Problem] = [], intact: Int = 0, added: Int = 0, wasCancelled: Bool = false) {
        self.problems = problems
        self.intact = intact
        self.added = added
        self.wasCancelled = wasCancelled
    }

    public var isIntact: Bool {
        problems.isEmpty && !wasCancelled
    }
}

/// Remembers checksums of whole folders, and compares them later. Only ever reads the folders.
public final class ArchiveChecker: Sendable {
    public struct Progress: Sendable, Equatable {
        public var name = ""
        public var bytesDone: Int64 = 0
        public var bytesTotal: Int64 = 0

        public init() {}

        public var fraction: Double? {
            bytesTotal > 0 ? min(1, Double(bytesDone) / Double(bytesTotal)) : nil
        }
    }

    struct Record: Codable, Equatable {
        /// Below the archive's folder.
        var path: String
        var size: Int64
        var seconds: Int
        var nanoseconds: Int
        var hash: Data
    }

    struct Found {
        var path: String
        var size: Int64
        var modified: timespec
        var isInCloud: Bool
    }

    public static let standardFolder = URL.applicationSupportDirectory.appending(path: "GGEZ Disk/Archives")

    private let folder: URL
    private let isCancelled = Atomic<Bool>(false)
    private let progress = Mutex(Progress())

    public init(folder: URL = ArchiveChecker.standardFolder) {
        self.folder = folder
    }

    public func cancel() {
        isCancelled.store(true, ordering: .relaxed)
    }

    private var isStopped: Bool {
        isCancelled.load(ordering: .relaxed)
    }

    public var currentProgress: Progress {
        progress.withLock(\.self)
    }

    // MARK: Saved archives

    /// Newest first.
    public func archives() -> [Archive] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }.compactMap { file in
            (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Archive.self, from: $0) }
        }.sorted { $0.remembered > $1.remembered }
    }

    public func forget(_ archive: Archive) {
        for file in [headerFile(archive.id), recordsFile(archive)] {
            try? FileManager.default.removeItem(at: file)
        }
    }

    private func headerFile(_ id: UUID) -> URL {
        folder.appending(path: id.uuidString + ".json")
    }

    private func recordsFile(_ archive: Archive) -> URL {
        folder.appending(path: (archive.recordsID ?? archive.id).uuidString + ".files")
    }

    private func save(_ data: Data, to file: URL) throws(OperationError) {
        do {
            // Names of files are private, so other accounts on this Mac can't read them.
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            // Everything that can fail comes before the new file takes the old one's place.
            let draft = folder.appending(path: ".draft-" + UUID().uuidString)
            defer { unlink(draft.path) }
            try data.write(to: draft)
            guard chmod(draft.path, 0o600) == 0,
                  rename(draft.path, file.path) == 0 else { throw OperationError.from(errno: errno) }
        } catch {
            throw .unsupported("The checksums couldn't be saved.")
        }
    }

    private func save(_ archive: Archive) throws(OperationError) {
        guard let data = try? JSONEncoder().encode(archive)
        else { throw .unsupported("The checksums couldn't be saved.") }
        try save(data, to: headerFile(archive.id))
    }

    func records(of archive: Archive) -> [Record]? {
        guard let packed = try? Data(contentsOf: recordsFile(archive)) as NSData,
              let data = try? packed.decompressed(using: .lzfse) as Data
        else { return nil }
        guard let records = try? PropertyListDecoder().decode([Record].self, from: data) else { return nil }
        // Early versions could give two files the same name. Then one of them would never be missed.
        return Set(records.map { Array($0.path.utf8) }).count == records.count ? records : nil
    }

    // MARK: Remembering

    /// Reads every file once. `replacing` keeps an archive's place in the list and starts it afresh.
    public func remember(_ path: String, replacing old: Archive? = nil) throws(OperationError) -> Archive {
        let (files, unreadable) = try list(path)
        guard unreadable.isEmpty else {
            throw .unsupported("“\(unreadable[0])” can't be read, so it couldn't be checked later either.")
        }
        guard !files.contains(where: \.isInCloud) else {
            throw .unsupported("Some files in here are only in iCloud. Download them first.")
        }
        guard !files.isEmpty else { throw .unsupported("There are no files in this folder.") }
        progress.withLock { $0.bytesTotal = files.reduce(0) { $0 + $1.size } }
        var records: [Record] = []
        records.reserveCapacity(files.count)
        for file in files {
            guard let hash = try hash(file, in: path) else {
                throw .unsupported("“\(file.path)” couldn't be read completely.")
            }
            records.append(Record(
                path: file.path, size: file.size, seconds: file.modified.tv_sec, nanoseconds: file.modified.tv_nsec,
                hash: hash
            ))
        }
        let shown = PathMapper.system.finderPath(path)
        var info = statfs()
        let mount = statfs(path, &info) == 0
            ? withUnsafeBytes(of: info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } : ""
        var archive = Archive(
            id: old?.id ?? UUID(), name: (shown as NSString).lastPathComponent, path: shown,
            drive: Volume.permanentID(at: path),
            placeOnDrive: mount == "/" ? "" : Self.path(path, below: mount) ?? "",
            remembered: .now, fileCount: records.count, size: files.reduce(0) { $0 + $1.size }
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(records),
              let packed = try? (data as NSData).compressed(using: .lzfse) as Data
        else { throw .unsupported("The checksums couldn't be saved.") }
        // The list first, under a new name. Only when the header points to it does it count, and until
        // then the old pair stays as it was.
        archive.recordsID = UUID()
        try save(packed, to: recordsFile(archive))
        do throws(OperationError) {
            try save(archive)
        } catch {
            try? FileManager.default.removeItem(at: recordsFile(archive))
            throw error
        }
        if let old { try? FileManager.default.removeItem(at: recordsFile(old)) }
        return archive
    }

    // MARK: Checking

    /// Compares the folder at `path` with what was remembered.
    public func check(_ archive: Archive, at path: String) throws(OperationError) -> ArchiveReport {
        guard let records = records(of: archive)
        else { throw .unsupported("The saved checksums can't be relied on. Remember the folder again.") }
        let (files, unreadable) = try list(path)
        // By bytes: Swift takes two spellings of an accent for the same name, but not every drive does.
        let current = Dictionary(files.map { (Array($0.path.utf8), $0) }) { first, _ in first }
        progress.withLock { $0.bytesTotal = records.reduce(0) { $0 + (current[Array($1.path.utf8)]?.size ?? 0) } }
        var report = ArchiveReport()
        func note(_ record: Record, _ kind: ArchiveReport.Problem.Kind) {
            report.problems.append(.init(path: record.path, kind: kind))
        }
        for record in records {
            if isStopped {
                report.wasCancelled = true
                return report
            }
            guard let file = current[Array(record.path.utf8)] else {
                // Inside a folder that can't be read, nobody knows whether it's there.
                let isHidden = unreadable.contains { $0.isEmpty || record.path == $0 || Self.path(
                    record.path,
                    below: $0
                ) != nil }
                note(record, isHidden ? .unreadable : .missing)
                continue
            }
            let isSameDate = file.modified.tv_sec == record.seconds && file.modified.tv_nsec == record.nanoseconds
            if file.size != record.size {
                note(record, isSameDate ? .damaged : .edited)
                progress.withLock { $0.bytesDone += file.size }
                continue
            }
            let hash: Data?
            do throws(OperationError) {
                hash = file.isInCloud ? nil : try self.hash(file, in: path)
            } catch {
                report.wasCancelled = true
                return report
            }
            if let hash {
                if hash == record.hash { report.intact += 1 } else { note(record, isSameDate ? .damaged : .edited) }
            } else {
                note(record, .unreadable)
            }
        }
        let known = Set(records.map { Array($0.path.utf8) })
        report.added = files.count { !known.contains(Array($0.path.utf8)) }
        var updated = archive
        updated.checked = .now
        updated.wasIntact = report.isIntact
        updated.noteAdded(report.added)
        try save(updated)
        return report
    }

    // MARK: Reading

    /// The rest of `path` inside `folder`. Counts bytes, because an accent at the start of a name merges
    /// with the slash before it as far as Swift's characters are concerned.
    static func path(_ path: String, below folder: String) -> String? {
        let path = path.utf8, folder = folder.utf8
        guard path.count > folder.count + 1, path.starts(with: folder),
              path[path.index(path.startIndex, offsetBy: folder.count)] == UInt8(ascii: "/")
        else { return nil }
        return String(decoding: path.dropFirst(folder.count + 1), as: UTF8.self)
    }

    /// Files the system keeps for itself, which change all the time.
    private static let ignored: Set<String> = [
        ".DS_Store", ".Spotlight-V100", ".fseventsd", ".Trashes", ".TemporaryItems", ".DocumentRevisions-V100",
        ".localized",
    ]

    private func list(_ path: String) throws(OperationError) -> (files: [Found], unreadable: [String]) {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else { throw .missing }
        guard isFolder.boolValue else { throw .unsupported("Only folders can be remembered.") }
        // Reading must not download anything.
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        )
        var files: [Found] = [], unreadable: [String] = [], isCancelled = false
        path.withCString { start in
            var list: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: start), nil]
            guard let walk = fts_open(&list, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return }
            defer { fts_close(walk) }
            while let entry = fts_read(walk) {
                if isStopped {
                    isCancelled = true
                    return
                }
                let place = Self.path(String(cString: entry.pointee.fts_path), below: path) ?? ""
                switch Int32(entry.pointee.fts_info) {
                case FTS_D where Self.ignored.contains((place as NSString).lastPathComponent):
                    fts_set(walk, entry, FTS_SKIP)
                case FTS_F:
                    guard let info = entry.pointee.fts_statp?.pointee,
                          !Self.ignored.contains((place as NSString).lastPathComponent)
                    else { continue }
                    files.append(Found(
                        path: place, size: info.st_size, modified: info.st_mtimespec,
                        isInCloud: info.st_flags & UInt32(SF_DATALESS) != 0
                    ))
                case FTS_DNR, FTS_ERR, FTS_NS: unreadable.append(place)
                default: break
                }
            }
        }
        if isCancelled { throw .cancelled }
        return (files, unreadable)
    }

    /// Nil if the file can't be read from start to end, or changes meanwhile.
    private func hash(_ file: Found, in folder: String) throws(OperationError) -> Data? {
        progress.withLock { $0.name = file.path }
        let descriptor = open(folder + "/" + file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        // What matters is what's on the drive, not what macOS still remembers of it.
        _ = fcntl(descriptor, F_NOCACHE, 1)
        var hash = SHA256(), done: Int64 = 0
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 1 << 20, alignment: 16384)
        defer { buffer.deallocate() }
        while true {
            if isStopped { throw .cancelled }
            let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            done += Int64(count)
            progress.withLock { $0.bytesDone += Int64(count) }
        }
        var info = stat()
        guard done == file.size, fstat(descriptor, &info) == 0, info.st_mtimespec.tv_sec == file.modified.tv_sec,
              info.st_mtimespec.tv_nsec == file.modified.tv_nsec
        else { return nil }
        return Data(hash.finalize())
    }
}
