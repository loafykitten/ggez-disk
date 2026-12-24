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

        public init(name: String = "", bytesDone: Int64 = 0, bytesTotal: Int64 = 0) {
            self.name = name
            self.bytesDone = bytesDone
            self.bytesTotal = bytesTotal
        }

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
    private let progressMeta = Mutex<(name: String, bytesTotal: Int64)>(("", 0))
    private let bytesDone = Atomic<Int64>(0)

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
        let meta = progressMeta.withLock(\.self)
        return Progress(name: meta.name, bytesDone: bytesDone.load(ordering: .relaxed), bytesTotal: meta.bytesTotal)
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
        let totalBytes = files.reduce(Int64(0)) { $0 + $1.size }
        bytesDone.store(0, ordering: .relaxed)
        progressMeta.withLock { $0 = ("", totalBytes) }
        let hashes = try hashAll(files, in: path, totalBytes: totalBytes, stopOnError: true)
        var records: [Record] = []
        records.reserveCapacity(files.count)
        for (file, hash) in zip(files, hashes) {
            guard let hash else {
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
            remembered: .now, fileCount: records.count, size: totalBytes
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
        var current: [[UInt8]: Found] = [:]
        current.reserveCapacity(files.count)
        for file in files {
            let key = Array(file.path.utf8)
            if current[key] == nil { current[key] = file }
        }
        let recordKeys = records.map { Array($0.path.utf8) }
        var totalBytes: Int64 = 0
        var toHashIndices: [Int] = []
        var toHashFiles: [Found] = []
        toHashIndices.reserveCapacity(records.count)
        toHashFiles.reserveCapacity(records.count)
        for (index, record) in records.enumerated() {
            guard let file = current[recordKeys[index]] else { continue }
            totalBytes += file.size
            if file.size == record.size, !file.isInCloud {
                toHashIndices.append(index)
                toHashFiles.append(file)
            }
        }
        bytesDone.store(0, ordering: .relaxed)
        progressMeta.withLock { $0 = ("", totalBytes) }
        var report = ArchiveReport()
        let hashes: [Data?]
        do throws(OperationError) {
            hashes = try hashAll(toHashFiles, in: path, totalBytes: totalBytes, stopOnError: false)
        } catch {
            report.wasCancelled = true
            return report
        }
        var hashByRecord: [Int: Data?] = [:]
        hashByRecord.reserveCapacity(toHashIndices.count)
        for (offset, recordIndex) in toHashIndices.enumerated() {
            hashByRecord[recordIndex] = hashes[offset]
        }
        func note(_ record: Record, _ kind: ArchiveReport.Problem.Kind) {
            report.problems.append(.init(path: record.path, kind: kind))
        }
        for (index, record) in records.enumerated() {
            if isStopped {
                report.wasCancelled = true
                return report
            }
            guard let file = current[recordKeys[index]] else {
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
                bytesDone.add(file.size, ordering: .relaxed)
                continue
            }
            if file.isInCloud {
                note(record, .unreadable)
                continue
            }
            if let hash = hashByRecord[index] ?? nil {
                if hash == record.hash { report.intact += 1 } else { note(record, isSameDate ? .damaged : .edited) }
            } else {
                note(record, .unreadable)
            }
        }
        let known = Set(recordKeys)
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
                case FTS_D where Self.isIgnored(place):
                    fts_set(walk, entry, FTS_SKIP)
                case FTS_F:
                    guard let info = entry.pointee.fts_statp?.pointee, !Self.isIgnored(place)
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

    private static func isIgnored(_ relativePath: String) -> Bool {
        let utf8 = relativePath.utf8
        let start = utf8.lastIndex(of: UInt8(ascii: "/")).map { utf8.index(after: $0) } ?? utf8.startIndex
        return ignored.contains(String(decoding: utf8[start...], as: UTF8.self))
    }

    private static let chunkBytes = 1 << 20

    /// Hashes all files in order. On solid-state drives with enough files, hashes several in parallel;
    /// on rotating or unknown drives (and single large files), reads strictly sequentially on one thread
    /// while a second thread hashes the previous chunk.
    private func hashAll(
        _ files: [Found], in folder: String, totalBytes: Int64, stopOnError: Bool
    ) throws(OperationError) -> [Data?] {
        guard !files.isEmpty else { return [] }
        if isStopped { throw .cancelled }
        let medium = Volume.medium(at: folder)
        if medium == .solidState, files.count > 1, totalBytes >= 4 << 20 {
            return try hashParallel(files, in: folder, workers: min(4, files.count), stopOnError: stopOnError)
        }
        return try hashSequentialReadAhead(files, in: folder, stopOnError: stopOnError)
    }

    /// Parallel file hashing for solid-state drives, preserving exact first-error determinism.
    private func hashParallel(
        _ files: [Found], in folder: String, workers: Int, stopOnError: Bool
    ) throws(OperationError) -> [Data?] {
        let count = files.count
        let results = Mutex([Data?](repeating: nil, count: count))
        let nextIndex = Atomic<Int>(0)
        let firstError = Atomic<Int>(count)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "ggez.archive.hash", qos: .userInitiated, attributes: .concurrent)

        for _ in 0 ..< workers {
            group.enter()
            queue.async { [self] in
                defer { group.leave() }
                setiopolicy_np(
                    IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD,
                    IOPOL_MATERIALIZE_DATALESS_FILES_OFF
                )
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunkBytes, alignment: 16384)
                defer { buffer.deallocate() }
                while true {
                    if isStopped { return }
                    let index = nextIndex.wrappingAdd(1, ordering: .relaxed).oldValue
                    if index >= count { return }
                    if stopOnError, index >= firstError.load(ordering: .relaxed) { return }
                    let file = files[index]
                    let digest: Data?
                    do {
                        digest = try hashOne(file, in: folder, buffer: buffer)
                    } catch {
                        return
                    }
                    if let digest {
                        results.withLock { $0[index] = digest }
                    } else if stopOnError {
                        var current = firstError.load(ordering: .relaxed)
                        while index < current {
                            let (exchanged, original) = firstError.compareExchange(
                                expected: current, desired: index, ordering: .relaxed
                            )
                            if exchanged { break }
                            current = original
                        }
                    }
                }
            }
        }
        group.wait()
        if isStopped { throw .cancelled }
        return results.withLock(\.self)
    }

    /// Strictly sequential I/O on one reader thread, double-buffered so hashing overlaps disk reads.
    /// Never issues concurrent seeks on rotating disks.
    func hashSequentialReadAhead(
        _ files: [Found], in folder: String, stopOnError: Bool
    ) throws(OperationError) -> [Data?] {
        let pipe = ArchiveReadAheadPipe(chunkBytes: Self.chunkBytes)
        let readerGroup = DispatchGroup()
        readerGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            defer {
                pipe.send(.finished)
                readerGroup.leave()
            }
            readSequentially(files, in: folder, stopOnError: stopOnError, into: pipe)
        }

        var results = [Data?](repeating: nil, count: files.count)
        var currentIndex = 0
        var hash = SHA256()
        var cancelled = false
        loop: while true {
            switch pipe.receive() {
            case let .chunk(slot, length):
                if isStopped {
                    pipe.releaseSlot(slot)
                    pipe.abort()
                    cancelled = true
                    break loop
                }
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: pipe.buffers[slot][..<length]))
                pipe.releaseSlot(slot)
            case let .fileDone(ok):
                if ok { results[currentIndex] = Data(hash.finalize()) }
                hash = SHA256()
                currentIndex += 1
            case .finished:
                break loop
            }
        }
        readerGroup.wait()
        if cancelled || isStopped { throw .cancelled }
        return results
    }

    private func readSequentially(
        _ files: [Found], in folder: String, stopOnError: Bool, into pipe: ArchiveReadAheadPipe
    ) {
        setiopolicy_np(
            IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD, IOPOL_MATERIALIZE_DATALESS_FILES_OFF
        )
        for file in files {
            if isStopped { return }
            progressMeta.withLock { $0.name = file.path }
            let descriptor = open(folder + "/" + file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard descriptor >= 0 else {
                pipe.send(.fileDone(ok: false))
                if stopOnError { return }
                continue
            }
            // What matters is what's on the drive, not what macOS still remembers of it.
            _ = fcntl(descriptor, F_NOCACHE, 1)
            var done: Int64 = 0, readFailed = false
            while true {
                if isStopped {
                    close(descriptor)
                    return
                }
                guard let slot = pipe.acquireSlot() else {
                    close(descriptor)
                    return
                }
                let buffer = pipe.buffers[slot]
                var count = 0
                while true {
                    count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
                    if count < 0, errno == EINTR { continue }
                    break
                }
                if count <= 0 {
                    pipe.releaseSlot(slot)
                    if count < 0 { readFailed = true }
                    break
                }
                done += Int64(count)
                bytesDone.add(Int64(count), ordering: .relaxed)
                pipe.send(.chunk(slot: slot, length: count))
            }
            var info = stat()
            let ok = !readFailed && done == file.size && fstat(descriptor, &info) == 0
                && info.st_mtimespec.tv_sec == file.modified.tv_sec
                && info.st_mtimespec.tv_nsec == file.modified.tv_nsec
            close(descriptor)
            pipe.send(.fileDone(ok: ok))
            if stopOnError, !ok { return }
        }
    }

    /// Nil if the file can't be read from start to end, or changes meanwhile.
    private func hashOne(
        _ file: Found, in folder: String, buffer: UnsafeMutableRawBufferPointer
    ) throws(OperationError) -> Data? {
        progressMeta.withLock { $0.name = file.path }
        let descriptor = open(folder + "/" + file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        // What matters is what's on the drive, not what macOS still remembers of it.
        _ = fcntl(descriptor, F_NOCACHE, 1)
        var hash = SHA256(), done: Int64 = 0
        while true {
            if isStopped { throw .cancelled }
            let count = Darwin.read(descriptor, buffer.baseAddress, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count >= 0 else { return nil }
            if count == 0 { break }
            hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[..<count]))
            done += Int64(count)
            bytesDone.add(Int64(count), ordering: .relaxed)
        }
        var info = stat()
        guard done == file.size, fstat(descriptor, &info) == 0, info.st_mtimespec.tv_sec == file.modified.tv_sec,
              info.st_mtimespec.tv_nsec == file.modified.tv_nsec
        else { return nil }
        return Data(hash.finalize())
    }
}

/// Two reusable aligned buffers passed between the sequential reader and the hasher.
private final class ArchiveReadAheadPipe: @unchecked Sendable {
    enum Event {
        case chunk(slot: Int, length: Int)
        case fileDone(ok: Bool)
        case finished
    }

    let buffers: [UnsafeMutableRawBufferPointer]
    private let lock = NSCondition()
    private var freeSlots = [0, 1]
    private var queue: [Event] = []
    private var aborted = false

    init(chunkBytes: Int) {
        buffers = [
            UnsafeMutableRawBufferPointer.allocate(byteCount: chunkBytes, alignment: 16384),
            UnsafeMutableRawBufferPointer.allocate(byteCount: chunkBytes, alignment: 16384),
        ]
    }

    deinit {
        for buffer in buffers {
            buffer.deallocate()
        }
    }

    func acquireSlot() -> Int? {
        lock.lock()
        defer { lock.unlock() }
        while freeSlots.isEmpty, !aborted {
            lock.wait()
        }
        return aborted ? nil : freeSlots.removeLast()
    }

    func releaseSlot(_ slot: Int) {
        lock.lock()
        freeSlots.append(slot)
        lock.signal()
        lock.unlock()
    }

    func send(_ event: Event) {
        lock.lock()
        queue.append(event)
        lock.signal()
        lock.unlock()
    }

    func receive() -> Event {
        lock.lock()
        defer { lock.unlock() }
        while queue.isEmpty {
            lock.wait()
        }
        return queue.removeFirst()
    }

    func abort() {
        lock.lock()
        aborted = true
        lock.broadcast()
        lock.unlock()
    }
}
