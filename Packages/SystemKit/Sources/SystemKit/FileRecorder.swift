import CoreServices
import Darwin
import Foundation
import ProcessKit
import Synchronization

/// What was written between pressing Start and Stop.
public struct RecordingResult: Sendable, Hashable {
    public struct File: Sendable, Hashable, Identifiable {
        public var path: String
        /// Space it takes now.
        public var size: Int64
        /// The program that wrote it, if known.
        public var writer: String?

        public var id: String {
            path
        }

        public init(path: String, size: Int64, writer: String? = nil) {
            self.path = path
            self.size = size
            self.writer = writer
        }
    }

    public struct Place: Sendable, Hashable, Identifiable {
        public var path: String
        public var size: Int64
        public var files: Int
        /// Whoever wrote most of it.
        public var writer: String?

        public var id: String {
            path
        }

        public init(path: String, size: Int64, files: Int, writer: String? = nil) {
            self.path = path
            self.size = size
            self.files = files
            self.writer = writer
        }
    }

    public struct Writer: Sendable, Hashable, Identifiable {
        public var name: String
        /// Bytes it sent to the drive, including for files that are gone again.
        public var bytesWritten: Int64
        public var newFiles: Int
        public var newSize: Int64

        public var id: String {
            name
        }

        public init(name: String, bytesWritten: Int64, newFiles: Int, newSize: Int64) {
            self.name = name
            self.bytesWritten = bytesWritten
            self.newFiles = newFiles
            self.newSize = newSize
        }
    }

    public var started: Date
    public var ended: Date
    /// Largest first.
    public var newFiles: [File]
    /// They existed before, so only their present size is known.
    public var changedFiles: [File]
    /// Made and removed again, or only removed.
    public var goneCount: Int
    /// Free space, second by second.
    public var freeSpace: [Int64]
    /// macOS couldn't keep up, so some files may be missing.
    public var isIncomplete: Bool
    /// Nil when the helper wasn't there to see who did it.
    public var writers: [Writer]?

    public init(
        started: Date, ended: Date, newFiles: [File], changedFiles: [File], goneCount: Int, freeSpace: [Int64],
        isIncomplete: Bool, writers: [Writer]? = nil
    ) {
        self.started = started
        self.ended = ended
        self.newFiles = newFiles
        self.changedFiles = changedFiles
        self.goneCount = goneCount
        self.freeSpace = freeSpace
        self.isIncomplete = isIncomplete
        self.writers = writers
    }

    public var newSize: Int64 {
        newFiles.reduce(0) { $0 + $1.size }
    }

    /// The most space that was taken at any moment.
    public var peakUse: Int64 {
        guard let first = freeSpace.first, let least = freeSpace.min() else { return 0 }
        return max(0, first - least)
    }

    /// Space taken in the end. Negative if there's more free space than before.
    public var finalUse: Int64 {
        guard let first = freeSpace.first, let last = freeSpace.last else { return 0 }
        return first - last
    }

    // MARK: Who

    /// Adds who wrote each file. Names in the trace can be shortened at the front or relative, so a
    /// file belongs to whoever has the longest matching ending.
    public func attributed(with trace: WriteTrace) -> RecordingResult {
        var result = self
        var byName: [Substring: [(path: [UInt8], entry: WriteTrace.Entry)]] = [:]
        byName.reserveCapacity(trace.entries.count)
        let dataPrefix = "/System/Volumes/Data/"
        for entry in trace.entries {
            let trimmed: Substring = if entry.name.hasPrefix(dataPrefix) {
                entry.name.dropFirst("/System/Volumes/Data".count)
            } else {
                entry.name[...]
            }
            byName[Self.lastPart(trimmed), default: []].append((Array(trimmed.utf8), entry))
        }
        func writer(of path: String) -> String? {
            guard let candidates = byName[Self.lastPart(path[...])] else { return nil }
            func find(in bytes: UnsafeBufferPointer<UInt8>) -> String? {
                var best: (length: Int, bytes: Int64, name: String)?
                for candidate in candidates where Self.matches(candidate.path, end: bytes) {
                    let score = (candidate.path.count, candidate.entry.bytes, candidate.entry.process)
                    if best == nil || (score.0, score.1) > (best!.length, best!.bytes) { best = score }
                }
                return best?.name
            }
            if let matched = path.utf8.withContiguousStorageIfAvailable({ find(in: $0) }) { return matched }
            return Array(path.utf8).withUnsafeBufferPointer { find(in: $0) }
        }
        for index in result.newFiles.indices {
            result.newFiles[index].writer = writer(of: result.newFiles[index].path)
        }
        for index in result.changedFiles.indices {
            result.changedFiles[index].writer = writer(of: result.changedFiles[index].path)
        }
        var writers: [String: Writer] = [:]
        for entry in trace.entries {
            writers[entry.process, default: Writer(name: entry.process, bytesWritten: 0, newFiles: 0, newSize: 0)]
                .bytesWritten += entry.bytes
        }
        for file in result.newFiles {
            guard let name = file.writer else { continue }
            writers[name]?.newFiles += 1
            writers[name]?.newSize += file.size
        }
        result.writers = writers.values.filter { $0.bytesWritten > 0 || $0.newFiles > 0 }
            .sorted { ($0.newSize, $0.bytesWritten, $1.name) > ($1.newSize, $1.bytesWritten, $0.name) }
        result.isIncomplete = isIncomplete || trace.isTruncated
        return result
    }

    private static func lastPart(_ path: Substring) -> Substring {
        let utf8 = path.utf8
        guard let slash = utf8.lastIndex(of: UInt8(ascii: "/")) else { return path }
        return path[utf8.index(after: slash)...]
    }

    /// Whole parts only, unless the name was cut off: "b/c" is the end of "/a/b/c", but not of "/a/xb/c".
    static func matches(_ name: [UInt8], end path: [UInt8]) -> Bool {
        path.withUnsafeBufferPointer { matches(name, end: $0) }
    }

    private static func matches(_ name: [UInt8], end path: UnsafeBufferPointer<UInt8>) -> Bool {
        let nCount = name.count, pCount = path.count
        guard nCount <= pCount else { return false }
        let start = pCount - nCount
        for i in 0 ..< nCount where path[start + i] != name[i] {
            return false
        }
        if nCount == pCount { return true }
        if name.first == UInt8(ascii: "/") { return false }
        // Long names lose their beginning, in the middle of a part.
        return path[start - 1] == UInt8(ascii: "/") || nCount > 120
    }

    // MARK: Where

    /// The folders that say most about where things went. Starts at the top, and opens up the
    /// biggest folder as long as that tells more.
    public func places(limit: Int = 14) -> [Place] {
        guard !newFiles.isEmpty else { return [] }
        // Group files by their direct parent folder first, so 100k files in 500 folders only walk
        // the directory tree 500 times instead of 100,000 times.
        struct Bucket {
            var size: Int64 = 0
            var files = 0
            var writers: [String: Int64] = [:]
        }
        var buckets: [Substring: Bucket] = [:]
        for file in newFiles {
            let utf8 = file.path.utf8
            let parent: Substring = if let slash = utf8.lastIndex(of: UInt8(ascii: "/")) {
                file.path[..<slash]
            } else {
                ""
            }
            if buckets[parent] != nil {
                buckets[parent]!.size += file.size
                buckets[parent]!.files += 1
                if let writer = file.writer { buckets[parent]!.writers[writer, default: 0] += max(1, file.size) }
            } else {
                var writers: [String: Int64] = [:]
                if let writer = file.writer { writers[writer] = max(1, file.size) }
                buckets[parent] = Bucket(size: file.size, files: 1, writers: writers)
            }
        }

        final class Node {
            var size: Int64 = 0
            var files = 0
            var children: [Substring: Node] = [:]
            var ownSize: Int64 = 0
            var ownFiles = 0
            var writers: [String: Int64] = [:]
        }
        let root = Node()
        func addBucket(_ bucket: Bucket, to node: Node) {
            node.size += bucket.size
            node.files += bucket.files
            for (writer, amount) in bucket.writers {
                node.writers[writer, default: 0] += amount
            }
        }
        for (parentPath, bucket) in buckets {
            var node = root
            addBucket(bucket, to: node)
            for part in parentPath.split(separator: "/") {
                let next = node.children[part] ?? Node()
                node.children[part] = next
                node = next
                addBucket(bucket, to: node)
            }
            node.ownSize += bucket.size
            node.ownFiles += bucket.files
        }
        guard root.files > 0 else { return [] }

        /// A folder that only leads to one other folder says nothing by itself.
        func descend(_ path: String, _ node: Node) -> (String, Node) {
            var path = path, node = node
            while node.ownFiles == 0, node.children.count == 1, let (name, child) = node.children.first {
                path += "/" + name
                node = child
            }
            return (path, node)
        }
        var open = [descend("", root)], closed: [(String, Node, Int64, Int)] = []
        while let index = open.indices.max(by: { open[$0].1.size < open[$1].1.size }) {
            let (path, node) = open.remove(at: index)
            let isPackage = [".app", ".framework", ".bundle", ".git", "/node_modules", ".xcodeproj"]
                .contains { path.hasSuffix($0) }
            let depth = path.split(separator: "/").count
            // Opening it up mustn't make the list too long. Close to the top, a folder is never an answer.
            let wouldBe = open.count + closed.count + node.children.count + (node.ownFiles > 0 ? 1 : 0)
            if node.children.isEmpty || isPackage || (wouldBe > limit && depth >= 2) {
                closed.append((path, node, node.size, node.files))
                continue
            }
            if node.ownFiles > 0 { closed.append((path, node, node.ownSize, node.ownFiles)) }
            for (name, child) in node.children {
                open.append(descend(path + "/" + name, child))
            }
        }
        return closed.map { path, node, size, files in
            Place(
                path: path.isEmpty ? "/" : path, size: size, files: files,
                writer: node.writers.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
            )
        }.sorted { ($0.size, $1.path) > ($1.size, $0.path) }
    }
}

/// Notes which files change, anywhere on the Mac, using the same notices Spotlight and backups use.
public final class FileRecorder: Sendable {
    private struct FileKey: Hashable {
        var drive: Substring
        var id: UInt64

        init(path: String, id: UInt64) {
            // "/Volumes/Name/…" is on the drive "Name". Everything else is on the startup drive.
            let prefix = "/Volumes/"
            if path.hasPrefix(prefix) {
                let after = path.dropFirst(prefix.count)
                if let slash = after.utf8.firstIndex(of: UInt8(ascii: "/")), slash > after.startIndex {
                    drive = after[..<slash]
                } else {
                    drive = ""
                }
            } else {
                drive = ""
            }
            self.id = id
        }
    }

    private struct Notes {
        var paths: [String: UInt32] = [:]
        /// Files that came into being, by ID, because they often get their final name later.
        /// With the drive, because every drive counts its files from the start.
        var created: Set<FileKey> = []
        var isIncomplete = false
    }

    static let maximumFiles = 400_000
    private let notes = Mutex(Notes())
    private let stream = Mutex<Stream?>(nil)
    private let queue = DispatchQueue(label: "ggez.recorder", qos: .userInitiated)
    public let started = Date.now
    private let root: String

    /// Only passed around inside the lock.
    private struct Stream: @unchecked Sendable {
        var reference: FSEventStreamRef
    }

    public init?(root: String = "/") {
        self.root = root
        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagUseExtendedData |
            kFSEventStreamCreateFlagNoDefer
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let recorder = Unmanaged<FileRecorder>.fromOpaque(info).takeUnretainedValue()
            let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue()
            recorder.note(list, UnsafeBufferPointer(start: flags, count: count))
        }
        guard let reference = FSEventStreamCreate(
            nil, callback, &context, [root] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3,
            FSEventStreamCreateFlags(flags)
        ) else { return nil }
        FSEventStreamSetDispatchQueue(reference, queue)
        guard FSEventStreamStart(reference) else {
            FSEventStreamInvalidate(reference)
            FSEventStreamRelease(reference)
            return nil
        }
        let box = Stream(reference: reference)
        stream.withLock { $0 = box }
    }

    deinit { close() }

    private nonisolated(unsafe) static let pathKey = Unmanaged
        .passRetained(kFSEventStreamEventExtendedDataPathKey as CFString).toOpaque()
    private nonisolated(unsafe) static let fileIDKey = Unmanaged
        .passRetained(kFSEventStreamEventExtendedFileIDKey as CFString).toOpaque()

    private func note(_ list: CFArray, _ flags: UnsafeBufferPointer<FSEventStreamEventFlags>) {
        let lost = UInt32(
            kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped
                | kFSEventStreamEventFlagKernelDropped
        )
        let entryCount = min(CFArrayGetCount(list), flags.count)
        notes.withLock { notes in
            for index in 0 ..< entryCount {
                let eventFlags = flags[index]
                if eventFlags & lost != 0 { notes.isIncomplete = true }
                guard eventFlags & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 else { continue }
                guard let rawDict = CFArrayGetValueAtIndex(list, index) else { continue }
                let dict = unsafeBitCast(rawDict, to: CFDictionary.self)
                guard let rawPath = CFDictionaryGetValue(dict, Self.pathKey) else { continue }
                let path = unsafeBitCast(rawPath, to: CFString.self) as String
                if notes.paths[path] == nil, notes.paths.count >= Self.maximumFiles {
                    notes.isIncomplete = true
                    continue
                }
                notes.paths[path, default: 0] |= eventFlags
                let isNew = eventFlags & UInt32(
                    kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemCloned
                ) !=
                    0
                if isNew, let rawID = CFDictionaryGetValue(dict, Self.fileIDKey) {
                    var value: Int64 = 0
                    let number = unsafeBitCast(rawID, to: CFNumber.self)
                    if CFNumberGetValue(number, .sInt64Type, &value) {
                        notes.created.insert(FileKey(path: path, id: UInt64(bitPattern: value)))
                    }
                }
            }
        }
    }

    public var fileCount: Int {
        notes.withLock(\.paths.count)
    }

    private func close() {
        let open = stream.withLock { stream in
            defer { stream = nil }
            return stream
        }
        guard let reference = open?.reference else { return }
        FSEventStreamFlushSync(reference)
        FSEventStreamStop(reference)
        FSEventStreamInvalidate(reference)
        FSEventStreamRelease(reference)
        // Whatever is still being delivered finishes before this object goes away.
        queue.sync {}
    }

    /// Stops and looks at what's there now. Can take a moment, so not on the main thread.
    public func finish(freeSpace: [Int64], excluding ignored: [String] = []) -> RecordingResult {
        close()
        let notes = notes.withLock(\.self)
        var new: [RecordingResult.File] = [], changed: [RecordingResult.File] = [], gone = 0
        var seen: Set<UInt64> = []
        seen.reserveCapacity(notes.paths.count)
        let ignoredPrefixes = ignored.map { $0 + "/" }
        let dataPrefix = "/System/Volumes/Data/"
        let dataPrefixLen = "/System/Volumes/Data".count
        let written = UInt32(
            kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemCreated
                | kFSEventStreamEventFlagItemRenamed | kFSEventStreamEventFlagItemCloned
        )
        let baseStart = started.timeIntervalSince1970
        var secondsOnlyByDevice: [dev_t: Bool] = [:]
        for (raw, flags) in notes.paths {
            let path = raw.hasPrefix(dataPrefix) ? String(raw.dropFirst(dataPrefixLen)) : raw
            if !ignored.isEmpty,
               zip(ignored, ignoredPrefixes).contains(where: { path == $0 || path.hasPrefix($1) }) { continue }
            var info = stat()
            guard lstat(path, &info) == 0 else {
                if errno == ENOENT { gone += 1 }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFREG else { continue }
            // One file with several names, or noticed under both, takes its space once.
            let key = UInt64(UInt32(bitPattern: info.st_dev)) << 40 ^ info.st_ino
            guard seen.insert(key).inserted else { continue }
            let file = RecordingResult.File(path: path, size: Int64(info.st_blocks) * 512)
            let born = Double(info.st_birthtimespec.tv_sec) + Double(info.st_birthtimespec.tv_nsec) / 1e9
            // Unpacked files get the dates they were packed with, and then macOS moves the date they were
            // made back to exactly that. Notices alone don't prove it: macOS can repeat older ones.
            let touched = Double(info.st_ctimespec.tv_sec) + Double(info.st_ctimespec.tv_nsec) / 1e9
            // Older formats only know whole seconds. Cache per device to avoid repeated statfs calls.
            var wholeSecondsOnly = false
            if info.st_birthtimespec.tv_nsec == 0 {
                if let cached = secondsOnlyByDevice[info.st_dev] {
                    wholeSecondsOnly = cached
                } else {
                    let result = Self.knowsOnlySeconds(info, path)
                    secondsOnlyByDevice[info.st_dev] = result
                    wholeSecondsOnly = result
                }
            }
            let start = baseStart - (wholeSecondsOnly ? 1 : 0)
            let isUnpacked = notes.created.contains(FileKey(path: path, id: info.st_ino)) && touched >= start
                && info.st_mtimespec.tv_sec == info.st_birthtimespec.tv_sec
                && info.st_mtimespec.tv_nsec == info.st_birthtimespec.tv_nsec
            if born >= start || isUnpacked {
                new.append(file)
            } else if flags & written != 0 {
                changed.append(file)
            }
        }
        func order(_ files: [RecordingResult.File]) -> [RecordingResult.File] {
            files.sorted { ($0.size, $1.path) > ($1.size, $0.path) }
        }
        return RecordingResult(
            started: started, ended: .now, newFiles: order(new), changedFiles: order(changed), goneCount: gone,
            freeSpace: freeSpace, isIncomplete: notes.isIncomplete
        )
    }

    private static func knowsOnlySeconds(_ info: stat, _ path: String) -> Bool {
        guard info.st_birthtimespec.tv_nsec == 0 else { return false }
        var system = statfs()
        guard statfs(path, &system) == 0 else { return false }
        return withUnsafeBytes(of: system.f_fstypename) { String(
            decoding: $0.prefix { $0 != 0 },
            as: UTF8.self
        ) } != "apfs"
    }

    /// Free space on the drive with the user's files.
    public static func freeSpace(at path: String = "/System/Volumes/Data") -> Int64? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        return Int64(info.f_bavail) * Int64(info.f_bsize)
    }
}
