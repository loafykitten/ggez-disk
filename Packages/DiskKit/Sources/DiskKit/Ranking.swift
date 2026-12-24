import Foundation

/// Compact 16-byte stack key for short ASCII names and extensions, avoiding String allocations.
struct SmallASCIIKey: Hashable {
    var lo: UInt64 = 0
    var hi: UInt64 = 0

    init(lo: UInt64, hi: UInt64) {
        self.lo = lo
        self.hi = hi
    }

    init?(exactASCII bytes: some Collection<UInt8>) {
        let count = bytes.count
        guard count > 0, count <= 16 else { return nil }
        var lo: UInt64 = 0, hi: UInt64 = 0
        var i = 0
        for byte in bytes {
            guard byte != 0, byte < 0x80 else { return nil }
            if i < 8 {
                lo |= UInt64(byte) << (i * 8)
            } else {
                hi |= UInt64(byte) << ((i - 8) * 8)
            }
            i += 1
        }
        self.lo = lo
        self.hi = hi
    }

    init?(lowercasedASCII bytes: some Collection<UInt8>) {
        let count = bytes.count
        guard count > 0, count <= 16 else { return nil }
        var lo: UInt64 = 0, hi: UInt64 = 0
        var i = 0
        for byte in bytes {
            guard byte != 0, byte < 0x80 else { return nil }
            let lowered = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
            if i < 8 {
                lo |= UInt64(lowered) << (i * 8)
            } else {
                hi |= UInt64(lowered) << ((i - 8) * 8)
            }
            i += 1
        }
        self.lo = lo
        self.hi = hi
    }

    init?(exactASCII string: String) {
        self.init(exactASCII: string.utf8)
    }

    init?(lowercasedASCII string: String) {
        self.init(lowercasedASCII: string.utf8)
    }
}

/// Broad kinds of files, for filtering.
public enum FileCategory: String, CaseIterable, Sendable, Identifiable {
    case video = "Video", pictures = "Pictures", audio = "Audio", archives = "Archives"
    case diskImages = "Disk images", documents = "Documents", apps = "Apps"

    public var id: Self {
        self
    }

    static let extensions: [FileCategory: Set<String>] = [
        .video: [
            "mov",
            "mp4",
            "m4v",
            "mkv",
            "avi",
            "mts",
            "m2ts",
            "webm",
            "mpg",
            "mpeg",
            "wmv",
            "braw",
            "r3d",
            "mxf",
            "fcpbundle",
            "imovielibrary",
        ],
        .pictures: [
            "jpg",
            "jpeg",
            "png",
            "heic",
            "heif",
            "tif",
            "tiff",
            "gif",
            "raw",
            "dng",
            "cr2",
            "cr3",
            "nef",
            "arw",
            "raf",
            "psd",
            "psb",
            "webp",
            "photoslibrary",
            "lrcat",
            "lrdata",
            "aplibrary",
        ],
        .audio: ["mp3", "m4a", "wav", "aif", "aiff", "flac", "aac", "ogg", "caf", "logicx", "band", "alac"],
        .archives: ["zip", "gz", "tgz", "bz2", "xz", "7z", "rar", "tar", "zst", "pkg", "xip", "deb", "whl", "jar"],
        .diskImages: [
            "dmg",
            "iso",
            "img",
            "sparseimage",
            "sparsebundle",
            "vmdk",
            "qcow2",
            "vdi",
            "vhd",
            "vhdx",
            "utm",
            "vmwarevm",
            "pvm",
            "ipsw",
            "raw-disk",
        ],
        .documents: [
            "pdf",
            "doc",
            "docx",
            "pages",
            "xls",
            "xlsx",
            "numbers",
            "ppt",
            "pptx",
            "key",
            "txt",
            "csv",
            "rtf",
            "epub",
            "md",
            "json",
            "xml",
        ],
        .apps: ["app"],
    ]

    static let extensionKeys: [FileCategory: Set<SmallASCIIKey>] = extensions.mapValues { set in
        Set(set.compactMap(SmallASCIIKey.init(lowercasedASCII:)))
    }
}

public struct LargestQuery: Sendable, Equatable {
    public enum Subject: String, CaseIterable, Sendable, Identifiable {
        case folders = "Folders", files = "Files"
        public var id: Self {
            self
        }
    }

    public var subject = Subject.folders
    /// Files only.
    public var category: FileCategory?
    public var minimumSize: Int64 = 0
    /// Only items where nothing has been modified since.
    public var unmodifiedSince: Date?
    /// Rank every folder, including ones that merely wrap a single big folder.
    public var includesWrappers = false
    public var limit = 200

    public init() {}
}

public extension FileTree {
    /// Folders macOS shows as a single file, such as apps and photo libraries.
    func isPackage(_ node: NodeID) -> Bool {
        isDirectory(node) && hasExtension(node, keys: Self.packageExtensionKeys, fallback: Self.packageExtensions)
    }

    /// A folder that is best seen as one thing, judged by name alone.
    static func isUnitName(_ name: String) -> Bool {
        if let key = SmallASCIIKey(exactASCII: name), toolFolderKeys.contains(key) { return true }
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: UInt8(ascii: ".")), dot != utf8.startIndex else { return false }
        let ext = utf8[utf8.index(after: dot)...]
        guard ext.count <= 15 else { return false }
        if let key = SmallASCIIKey(lowercasedASCII: ext) { return packageExtensionKeys.contains(key) }
        return packageExtensions.contains(String(decoding: ext, as: UTF8.self).lowercased())
    }

    /// The path leads into an app, photo library or other package.
    static func isInsidePackage(_ path: String) -> Bool {
        path.split(separator: "/").contains { part in
            let utf8 = part.utf8
            guard let dot = utf8.lastIndex(of: UInt8(ascii: ".")), dot != utf8.startIndex else { return false }
            let ext = utf8[utf8.index(after: dot)...]
            guard ext.count <= 15 else { return false }
            if let key = SmallASCIIKey(lowercasedASCII: ext) { return packageExtensionKeys.contains(key) }
            return packageExtensions.contains(String(decoding: ext, as: UTF8.self).lowercased())
        }
    }

    /// Folders that tools fill and manage. What's inside means nothing to a person.
    internal func isToolFolder(_ node: NodeID) -> Bool {
        guard isDirectory(node) else { return false }
        let len = Int(nameLengths[Int(node)])
        guard len >= 4, len <= 12 else { return false }
        let start = Int(nameOffsets[Int(node)])
        guard let key = SmallASCIIKey(exactASCII: names[start ..< start + len]) else { return false }
        return Self.toolFolderKeys.contains(key)
    }

    internal func hasExtension(_ node: NodeID, keys: Set<SmallASCIIKey>, fallback: Set<String>) -> Bool {
        let len = Int(nameLengths[Int(node)])
        guard len >= 3 else { return false }
        let start = Int(nameOffsets[Int(node)])
        let end = start + len
        return names.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            // Extensions we care about are at most 15 bytes after the last dot.
            let minDot = max(start + 1, end - 16)
            var dot = end - 1
            while dot >= minDot {
                if base[dot] == UInt8(ascii: ".") {
                    let extStart = dot + 1
                    let extLen = end - extStart
                    if extLen == 0 { return false }
                    var lo: UInt64 = 0, hi: UInt64 = 0
                    var i = 0
                    var isASCII = true
                    while i < extLen {
                        let byte = base[extStart + i]
                        if byte == 0 || byte >= 0x80 {
                            isASCII = false
                            break
                        }
                        let lowered = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
                        if i < 8 {
                            lo |= UInt64(lowered) << (i * 8)
                        } else {
                            hi |= UInt64(lowered) << ((i - 8) * 8)
                        }
                        i += 1
                    }
                    if isASCII { return keys.contains(SmallASCIIKey(lo: lo, hi: hi)) }
                    let slice = UnsafeBufferPointer(start: base + extStart, count: extLen)
                    return fallback.contains(String(decoding: slice, as: UTF8.self).lowercased())
                }
                dot -= 1
            }
            return false
        }
    }

    internal func fileExtension(_ node: NodeID) -> String {
        let name = nameBytes(node)
        guard let dot = name.lastIndex(of: UInt8(ascii: ".")), dot > name.startIndex, name.endIndex - dot <= 16
        else { return "" }
        return String(decoding: name[(dot + 1)...], as: UTF8.self).lowercased()
    }

    private static let packageExtensions: Set<String> = [
        "app", "photoslibrary", "bundle", "framework", "xcframework", "plugin", "kext", "xcarchive", "sparsebundle",
        "fcpbundle", "imovielibrary", "logicx", "band", "musiclibrary", "tvlibrary", "vmwarevm", "utm", "pvm",
        "aplibrary", "theater", "lrdata", "pages", "numbers", "key", "rtfd", "xcodeproj", "xcworkspace", "playground",
        "docset", "appex", "component", "vst", "vst3", "scptd", "download", "simruntime",
    ]
    private static let packageExtensionKeys: Set<SmallASCIIKey> = Set(
        packageExtensions.compactMap(SmallASCIIKey.init(lowercasedASCII:))
    )
    private static let toolFolders: Set<String> = [
        "node_modules", ".git", "DerivedData", "Pods", ".venv", "venv", "__pycache__", ".build", ".gradle", ".cargo",
        ".rustup", ".npm", "target", ".Trash", ".Trashes",
    ]
    private static let toolFolderKeys: Set<SmallASCIIKey> = Set(
        toolFolders.compactMap(SmallASCIIKey.init(exactASCII:))
    )

    /// The biggest folders or files anywhere in the scan. `isAllowed` leaves out items the user
    /// couldn't act on anyway; what's inside them is still considered.
    func largest(
        _ query: LargestQuery, isAllowed: (NodeID) -> Bool = { _ in true }, isCancelled: () -> Bool = { false }
    ) -> [NodeID] {
        guard query.limit > 0 else { return [] }
        // More than needed, because some may turn out not to be allowed. If too many aren't, look deeper.
        var depth = max(5000, query.limit * 10)
        while true {
            let candidates = largestCandidates(query, limit: depth, isCancelled: isCancelled)
            var result: [NodeID] = []
            for node in candidates.sorted(in: self) where isAllowed(node) {
                result.append(node)
                if result.count == query.limit { break }
            }
            if result.count == query.limit || !candidates.isTruncated || isCancelled() { return result }
            depth *= 20
        }
    }

    private func largestCandidates(_ query: LargestQuery, limit: Int, isCancelled: () -> Bool) -> BiggestItems {
        let cutoff = query.unmodifiedSince.map { UInt32(clamping: Int64($0.timeIntervalSince1970)) }
        let wantsFolders = query.subject == .folders
        let extensions = query.category.flatMap { FileCategory.extensions[$0] }
        let extensionKeys = query.category.flatMap { FileCategory.extensionKeys[$0] }
        let minSize = max(1, query.minimumSize)
        let n = count
        guard n > 1 else { return BiggestItems(limit: limit) }

        // Marks folders whose contents are left out: packages, for folders also tool folders, and
        // everything inside those. Decided once per folder rather than for each item in it.
        var concealsContents = [Bool](repeating: false, count: n)
        var candidates = BiggestItems(limit: limit)
        let checkConceal = !(wantsFolders && query.includesWrappers)

        kinds.withUnsafeBufferPointer { kindsBuf in
            flags.withUnsafeBufferPointer { flagsBuf in
                parents.withUnsafeBufferPointer { parentsBuf in
                    totals.withUnsafeBufferPointer { totalsBuf in
                        newest.withUnsafeBufferPointer { newestBuf in
                            for index in 1 ..< n {
                                if index & 0xFFFF == 0, isCancelled() { break }
                                let kind = kindsBuf[index]
                                let isFolder = kind == .directory
                                if wantsFolders, !isFolder { continue }
                                let flag = flagsBuf[index]
                                if flag.contains(.removed) { continue }
                                let node = NodeID(index)
                                if concealsContents[Int(parentsBuf[index])] {
                                    if isFolder { concealsContents[index] = true }
                                    continue
                                }
                                var nodeIsPackage = false
                                var hides = false
                                if isFolder, checkConceal {
                                    nodeIsPackage = isPackage(node)
                                    if nodeIsPackage {
                                        hides = true
                                    } else if isToolFolder(node) {
                                        hides = wantsFolders || isTrashName(node)
                                    }
                                    if hides { concealsContents[index] = true }
                                }
                                let total = totalsBuf[index]
                                guard kind != .synthetic, total >= minSize else { continue }
                                // With part of a folder unread, there's no telling how recently it changed.
                                if let cutoff,
                                   newestBuf[index] == 0 || newestBuf[index] >= cutoff || flag.contains(.incomplete)
                                { continue }
                                if wantsFolders {
                                    guard !flag.contains(.mountPoint) else { continue }
                                    if !query.includesWrappers {
                                        // Skip wrapper check only once truncation is already recorded.
                                        if candidates.isTruncated, total < candidates.threshold { continue }
                                        if !hides, isWrapper(node) { continue }
                                    }
                                } else {
                                    // A package counts as a file, as in Finder.
                                    guard !isFolder || nodeIsPackage else { continue }
                                    if let extensionKeys, let extensions,
                                       !hasExtension(node, keys: extensionKeys, fallback: extensions) { continue }
                                }
                                candidates.add(node, in: self)
                            }
                        }
                    }
                }
            }
        }
        return candidates
    }

    internal func isTrashName(_ node: NodeID) -> Bool {
        let len = Int(nameLengths[Int(node)])
        guard len == 6 || len == 8 else { return false }
        let start = Int(nameOffsets[Int(node)])
        return names.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return false }
            let p = base + start
            // ".Trash" or ".Trashes"
            guard p[0] == 0x2E, p[1] == 0x54, p[2] == 0x72, p[3] == 0x61, p[4] == 0x73, p[5] == 0x68 else {
                return false
            }
            return len == 6 || (p[6] == 0x65 && p[7] == 0x73)
        }
    }

    /// Nearly everything in this folder is one subfolder, which is the interesting one.
    private func isWrapper(_ node: NodeID) -> Bool {
        let threshold = Double(totals[Int(node)]) * 0.9
        for child in childRange(node) {
            let idx = Int(child)
            if kinds[idx] == .directory, !flags[idx].contains(.removed), Double(totals[idx]) >= threshold {
                return true
            }
        }
        return false
    }
}

/// Keeps the biggest items seen, without holding on to or sorting all the others.
struct BiggestItems {
    let limit: Int
    private(set) var nodes: [NodeID] = []
    private(set) var threshold: Int64 = .min
    private var isHeapified = false
    /// Some items were dropped, so asking for more might find more.
    var isTruncated: Bool {
        hasDropped
    }

    var isFull: Bool {
        isHeapified
    }

    private var hasDropped = false

    init(limit: Int) {
        self.limit = limit
        if limit > 0 { nodes.reserveCapacity(min(limit, 8192)) }
    }

    mutating func add(_ node: NodeID, in tree: FileTree) {
        guard limit > 0 else {
            hasDropped = true
            return
        }
        if !isHeapified {
            nodes.append(node)
            if nodes.count == limit {
                buildHeap(in: tree)
                isHeapified = true
                threshold = tree.totals[Int(nodes[0])]
            }
            return
        }
        hasDropped = true
        let size = tree.totals[Int(node)]
        guard size >= threshold else { return }
        if size > threshold || isWorse(nodes[0], than: node, in: tree) {
            nodes[0] = node
            siftDown(0, in: tree)
            threshold = tree.totals[Int(nodes[0])]
        }
    }

    /// True if `a` ranks AFTER (is worse than) `b` in biggest-first order.
    /// The heap root is the worst element among the top `limit`.
    private func isWorse(_ a: NodeID, than b: NodeID, in tree: FileTree) -> Bool {
        let sizeA = tree.totals[Int(a)], sizeB = tree.totals[Int(b)]
        if sizeA != sizeB { return sizeA < sizeB }
        let startA = Int(tree.nameOffsets[Int(a)]), lenA = Int(tree.nameLengths[Int(a)])
        let startB = Int(tree.nameOffsets[Int(b)]), lenB = Int(tree.nameLengths[Int(b)])
        let cmp = tree.names.withUnsafeBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            let common = min(lenA, lenB)
            return common > 0 ? memcmp(base + startA, base + startB, common) : 0
        }
        if cmp != 0 { return cmp > 0 }
        if lenA != lenB { return lenA > lenB }
        return a > b
    }

    private mutating func buildHeap(in tree: FileTree) {
        guard nodes.count > 1 else { return }
        var i = nodes.count / 2 - 1
        while i >= 0 {
            siftDown(i, in: tree)
            i -= 1
        }
    }

    private mutating func siftDown(_ start: Int, in tree: FileTree) {
        let count = nodes.count
        var parent = start
        let value = nodes[parent]
        while true {
            let left = parent * 2 + 1
            if left >= count { break }
            let right = left + 1
            var worst = left
            if right < count, isWorse(nodes[right], than: nodes[left], in: tree) {
                worst = right
            }
            if !isWorse(nodes[worst], than: value, in: tree) { break }
            nodes[parent] = nodes[worst]
            parent = worst
        }
        nodes[parent] = value
    }

    func sorted(in tree: FileTree) -> [NodeID] {
        nodes.sorted { a, b in isWorse(b, than: a, in: tree) }
    }
}

public struct SearchResult: Sendable, Equatable {
    /// Biggest first, limited.
    public var nodes: [NodeID] = []
    public var matchCount = 0
    public init() {}
}

public extension FileTree {
    /// Finds names containing `text`, ignoring case and accents.
    func search(_ text: String, limit: Int = 500, isCancelled: @Sendable () -> Bool = { false }) -> SearchResult {
        let folded = Self.fold(text.replacing("/", with: ":")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !folded.isEmpty, count > 1 else { return SearchResult() }
        let needle = Array(folded.utf8)
        let isAsciiNeedle = needle.allSatisfy { $0 < 0x80 }
        let firstLower = needle[0]
        let firstUpper: UInt8 = (firstLower >= 0x61 && firstLower <= 0x7A) ? (firstLower & ~0x20) : firstLower
        let workers = max(1, min(8, count / 20000))
        let chunk = (count - 1) / workers + 1
        let found = Matches(count: workers)
        withoutActuallyEscaping(isCancelled) { isCancelled in
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                var biggest = BiggestItems(limit: limit)
                var matchCount = 0
                let range = min(count, 1 + worker * chunk) ..< min(count, 1 + (worker + 1) * chunk)
                names.withUnsafeBufferPointer { bytes in
                    guard let base = bytes.baseAddress else { return }
                    for index in range {
                        if index & 0xFFFF == 0, isCancelled() { return }
                        if flags[index].contains(.removed) || kinds[index] == .synthetic { continue }
                        let start = Int(nameOffsets[index])
                        let len = Int(nameLengths[index])
                        let name = UnsafeBufferPointer(start: base + start, count: len)
                        if Self.contains(
                            name, needle: needle, isAsciiNeedle: isAsciiNeedle,
                            firstLower: firstLower, firstUpper: firstUpper, folded: folded
                        ) {
                            matchCount += 1
                            biggest.add(NodeID(index), in: self)
                        }
                    }
                }
                found.set(biggest.nodes, count: matchCount, at: worker)
            }
        }
        var result = SearchResult()
        let merged = found.merged()
        result.matchCount = merged.count
        var biggest = BiggestItems(limit: limit)
        for part in merged.parts {
            for node in part {
                biggest.add(node, in: self)
            }
        }
        result.nodes = biggest.sorted(in: self)
        return result
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func contains(
        _ name: UnsafeBufferPointer<UInt8>, needle: [UInt8], isAsciiNeedle: Bool,
        firstLower: UInt8, firstUpper: UInt8, folded: String
    ) -> Bool {
        let len = name.count
        guard let ptr = name.baseAddress, len > 0 else { return false }
        // Fast 8-byte SWAR check for any non-ASCII byte (>= 0x80).
        var isPlain = true
        var i = 0
        while i + 8 <= len {
            var word: UInt64 = 0
            memcpy(&word, ptr + i, 8)
            if word & 0x8080_8080_8080_8080 != 0 {
                isPlain = false
                break
            }
            i += 8
        }
        if isPlain {
            while i < len {
                if ptr[i] >= 0x80 {
                    isPlain = false
                    break
                }
                i += 1
            }
        }
        // Names with accents need real folding. They're rare enough to do the slow way.
        guard isPlain else { return fold(String(decoding: name, as: UTF8.self)).contains(folded) }
        guard isAsciiNeedle, len >= needle.count else { return false }
        let needleCount = needle.count
        let limit = len - needleCount
        for start in 0 ... limit {
            let b0 = ptr[start]
            if b0 != firstLower, b0 != firstUpper { continue }
            var offset = 1
            while offset < needleCount {
                var byte = ptr[start + offset]
                if byte >= 0x41, byte <= 0x5A { byte |= 0x20 }
                if byte != needle[offset] { break }
                offset += 1
            }
            if offset == needleCount { return true }
        }
        return false
    }
}

private final class Matches: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [[NodeID]]
    private var counts: [Int]

    init(count: Int) {
        parts = Array(repeating: [], count: count)
        counts = Array(repeating: 0, count: count)
    }

    func set(_ nodes: [NodeID], count: Int, at index: Int) {
        lock.withLock {
            parts[index] = nodes
            counts[index] = count
        }
    }

    func merged() -> (parts: [[NodeID]], count: Int) {
        lock.withLock { (parts, counts.reduce(0, +)) }
    }
}
