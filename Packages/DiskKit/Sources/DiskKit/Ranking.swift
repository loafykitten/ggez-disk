import Foundation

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
        isDirectory(node) && Self.packageExtensions.contains(fileExtension(node))
    }

    /// A folder that is best seen as one thing, judged by name alone.
    static func isUnitName(_ name: String) -> Bool {
        if toolFolders.contains(name) { return true }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return false }
        return packageExtensions.contains(name[name.index(after: dot)...].lowercased())
    }

    /// The path leads into an app, photo library or other package.
    static func isInsidePackage(_ path: String) -> Bool {
        path.split(separator: "/").contains { part in
            guard let dot = part.lastIndex(of: "."), dot != part.startIndex else { return false }
            return packageExtensions.contains(part[part.index(after: dot)...].lowercased())
        }
    }

    /// Folders that tools fill and manage. What's inside means nothing to a person.
    internal func isToolFolder(_ node: NodeID) -> Bool {
        guard isDirectory(node), nameLengths[Int(node)] <= 14 else { return false }
        return Self.toolFolders.contains(rawName(node))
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
    private static let toolFolders: Set<String> = [
        "node_modules", ".git", "DerivedData", "Pods", ".venv", "venv", "__pycache__", ".build", ".gradle", ".cargo",
        ".rustup", ".npm", "target", ".Trash", ".Trashes",
    ]

    /// The biggest folders or files anywhere in the scan. `isAllowed` leaves out items the user
    /// couldn't act on anyway; what's inside them is still considered.
    func largest(
        _ query: LargestQuery, isAllowed: (NodeID) -> Bool = { _ in true }, isCancelled: () -> Bool = { false }
    ) -> [NodeID] {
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

        // Marks folders whose contents are left out: packages, for folders also tool folders, and
        // everything inside those. Decided once per folder rather than for each item in it.
        var concealsContents = [Bool](repeating: false, count: count)
        var candidates = BiggestItems(limit: limit)
        for index in 1 ..< max(1, count) {
            if index & 0xFFFF == 0, isCancelled() { break }
            let node = NodeID(index)
            if flags[index].contains(.removed) { continue }
            let isFolder = kinds[index] == .directory
            if concealsContents[Int(parents[index])] {
                concealsContents[index] = isFolder
                continue
            }
            if isFolder, !(wantsFolders && query.includesWrappers) {
                concealsContents[index] = hidesContents(node, forFolders: wantsFolders)
            }
            guard kinds[index] != .synthetic, totals[index] > 0, totals[index] >= query.minimumSize else { continue }
            // With part of a folder unread, there's no telling how recently it changed.
            if let cutoff,
               newest[index] == 0 || newest[index] >= cutoff || flags[index].contains(.incomplete) { continue }
            if wantsFolders {
                guard isFolder, !flags[index].contains(.mountPoint) else { continue }
                if !query.includesWrappers, isWrapper(node) { continue }
            } else {
                // A package counts as a file, as in Finder.
                guard !isFolder || isPackage(node) else { continue }
                if let extensions, !extensions.contains(fileExtension(node)) { continue }
            }
            candidates.add(node, in: self)
        }
        return candidates
    }

    private func hidesContents(_ node: NodeID, forFolders: Bool) -> Bool {
        if isPackage(node) { return true }
        guard isToolFolder(node) else { return false }
        // What's in the Trash can't be collected, so it would only crowd out what can.
        return forFolders || [".Trash", ".Trashes"].contains(rawName(node))
    }

    /// Nearly everything in this folder is one subfolder, which is the interesting one.
    private func isWrapper(_ node: NodeID) -> Bool {
        if isPackage(node) || isToolFolder(node) { return false }
        let size = totals[Int(node)]
        return childRange(node).contains { child in
            kinds[Int(child)] == .directory && !flags[Int(child)].contains(.removed)
                && Double(totals[Int(child)]) >= Double(size) * 0.9
        }
    }
}

/// Keeps the biggest items seen, without holding on to or sorting all the others.
struct BiggestItems {
    let limit: Int
    private(set) var nodes: [NodeID] = []
    private var threshold: Int64 = .min
    /// Some items were dropped, so asking for more might find more.
    var isTruncated: Bool {
        hasDropped || nodes.count > limit
    }

    private var hasDropped = false

    init(limit: Int) {
        self.limit = limit
        nodes.reserveCapacity(limit * 4)
    }

    mutating func add(_ node: NodeID, in tree: FileTree) {
        // Ties at the threshold stay in, because names decide between them.
        guard tree.totals[Int(node)] >= threshold else {
            hasDropped = true
            return
        }
        nodes.append(node)
        if nodes.count >= limit * 4 { trim(in: tree) }
    }

    private mutating func trim(in tree: FileTree) {
        nodes = Array(tree.sortedBySize(nodes).prefix(limit))
        hasDropped = true
        threshold = nodes.last.map { tree.totals[Int($0)] } ?? .min
    }

    func sorted(in tree: FileTree) -> [NodeID] {
        Array(tree.sortedBySize(nodes).prefix(limit))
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
        let workers = max(1, min(8, count / 20000))
        let chunk = (count - 1) / workers + 1
        let found = Matches(count: workers)
        withoutActuallyEscaping(isCancelled) { isCancelled in
            DispatchQueue.concurrentPerform(iterations: workers) { worker in
                var mine: [NodeID] = []
                let range = min(count, 1 + worker * chunk) ..< min(count, 1 + (worker + 1) * chunk)
                names.withUnsafeBufferPointer { bytes in
                    for index in range {
                        if index & 0xFFFF == 0, isCancelled() { return }
                        if flags[index].contains(.removed) || kinds[index] == .synthetic { continue }
                        let start = Int(nameOffsets[index])
                        let name = UnsafeBufferPointer(rebasing: bytes[start ..< start + Int(nameLengths[index])])
                        if Self.contains(name, needle: needle, folded: folded) { mine.append(NodeID(index)) }
                    }
                }
                found.set(mine, at: worker)
            }
        }
        var result = SearchResult()
        let all = found.all
        result.matchCount = all.count
        var biggest = BiggestItems(limit: limit)
        for node in all {
            biggest.add(node, in: self)
        }
        result.nodes = biggest.sorted(in: self)
        return result
    }

    private static func fold(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    private static func contains(_ name: UnsafeBufferPointer<UInt8>, needle: [UInt8], folded: String) -> Bool {
        var isPlain = true
        for byte in name where byte >= 0x80 {
            isPlain = false
            break
        }
        // Names with accents need real folding. They're rare enough to do the slow way.
        guard isPlain else { return fold(String(decoding: name, as: UTF8.self)).contains(folded) }
        guard name.count >= needle.count else { return false }
        for start in 0 ... name.count - needle.count {
            var offset = 0
            while offset < needle.count {
                var byte = name[start + offset]
                if byte >= 0x41, byte <= 0x5A { byte |= 0x20 }
                if byte != needle[offset] { break }
                offset += 1
            }
            if offset == needle.count { return true }
        }
        return false
    }
}

private final class Matches: @unchecked Sendable {
    private let lock = NSLock()
    private var parts: [[NodeID]]

    init(count: Int) {
        parts = Array(repeating: [], count: count)
    }

    func set(_ nodes: [NodeID], at index: Int) {
        lock.withLock { parts[index] = nodes }
    }

    var all: [NodeID] {
        lock.withLock { parts.flatMap(\.self) }
    }
}
