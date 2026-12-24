import Foundation
import ProcessKit
import Synchronization

public struct InstalledApp: Codable, Sendable, Hashable, Identifiable {
    public var path: String
    public var name: String
    public var bundleID: String?
    public var version: String
    public var architectures: MachO.Architectures
    public var changed: Date?

    public var id: String {
        path
    }

    public init(
        path: String, name: String, bundleID: String?, version: String,
        architectures: MachO.Architectures = .appleSilicon, changed: Date? = nil
    ) {
        self.path = path
        self.name = name
        self.bundleID = bundleID
        self.version = version
        self.architectures = architectures
        self.changed = changed
    }

    public init?(path: String) {
        guard let info = NSDictionary(contentsOfFile: path + "/Contents/Info.plist") as? [String: Any]
        else { return nil }
        self.path = path
        name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        bundleID = info["CFBundleIdentifier"] as? String
        version = info["CFBundleShortVersionString"] as? String ?? info["CFBundleVersion"] as? String ?? ""
        let program = info["CFBundleExecutable"] as? String ?? name
        architectures = MachO.architectures(of: path + "/Contents/MacOS/" + program) ?? []
        changed = (try? FileManager.default
            .attributesOfItem(atPath: path + "/Contents/Info.plist"))?[.modificationDate] as? Date
    }
}

/// Something an app keeps outside of itself.
public struct RelatedItem: Sendable, Hashable, Identifiable {
    public enum Evidence: Sendable, Hashable {
        /// Named exactly after the app's ID, or something only this app declares.
        case certain
        /// Has the app's name, which other things could have too.
        case likely
        /// Belongs to this app and others of the same company.
        case shared
    }

    public var path: String
    public var evidence: Evidence
    /// Why it's thought to belong to the app.
    public var reason: String
    public var size: Int64
    /// Some of it couldn't be measured.
    public var isIncomplete = false

    public var id: String {
        path
    }

    public init(path: String, evidence: Evidence, reason: String, size: Int64) {
        self.path = path
        self.evidence = evidence
        self.reason = reason
        self.size = size
    }
}

/// A program that only runs on Intel processors.
public struct IntelItem: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable {
        case app
        /// Inside an app that otherwise runs natively.
        case part(of: String)
        case plugin, tool
    }

    public var path: String
    public var kind: Kind

    public var id: String {
        path
    }

    public init(path: String, kind: Kind) {
        self.path = path
        self.kind = kind
    }
}

public enum AppInventory {
    /// Apps the user installed, including those one folder further down. Apple's own are elsewhere.
    public static func bundles(home: String = NSHomeDirectory(), roots: [String]? = nil) -> [String] {
        var result: [String] = []
        for root in roots ?? ["/Applications", home + "/Applications"] {
            for name in contents(root) {
                let path = root + "/" + name
                if name.hasSuffix(".app") {
                    result.append(path)
                } else if isFolder(path), !name.hasPrefix(".") {
                    result += contents(path).filter { $0.hasSuffix(".app") }.map { path + "/" + $0 }
                }
            }
        }
        // Links, such as Safari's, lead to an app that belongs to macOS.
        return result.filter { !isLink($0) }
    }

    public static func apps(home: String = NSHomeDirectory(), roots: [String]? = nil) -> [InstalledApp] {
        bundles(home: home, roots: roots).compactMap(InstalledApp.init(path:))
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // MARK: Related files

    /// Cached listing of the Library folders where apps keep their data, so looking up several apps
    /// doesn't list the same folders over and over.
    public struct LibraryIndex: Sendable {
        private struct Entry {
            var path: String
            var stem: String
            var isLikelyFolder: Bool
            var isMine: Bool
        }

        private let entries: [Entry]
        private let groupContainers: [String]
        private let groupContainersFolder: String

        public init(home: String = NSHomeDirectory()) {
            let folders: [(path: String, isMine: Bool, isLikely: Bool)] = [
                ("Application Support", true), ("Application Scripts", false), ("Caches", true), ("Containers", false),
                ("Preferences", false), ("HTTPStorages", false), ("WebKit", false), ("Saved Application State", false),
                ("Logs", true), ("LaunchAgents", false), ("Cookies", false),
            ].map { (home + "/Library/" + $0.0, true, $0.1) } + [
                ("/Library/Application Support", false, true), ("/Library/Caches", false, true),
                ("/Library/Preferences", false, false), ("/Library/Logs", false, true),
                ("/Library/LaunchAgents", false, false), ("/Library/LaunchDaemons", false, false),
                ("/Library/PrivilegedHelperTools", false, false),
            ]
            var entries: [Entry] = []
            for folder in folders {
                for item in AppInventory.contents(folder.path) {
                    var stem = item.lowercased()
                    for ending in [".plist", ".savedstate", ".binarycookies"] where stem.hasSuffix(ending) {
                        stem = String(stem.dropLast(ending.count))
                    }
                    entries.append(Entry(
                        path: folder.path + "/" + item, stem: stem,
                        isLikelyFolder: folder.isLikely, isMine: folder.isMine
                    ))
                }
            }
            self.entries = entries
            groupContainersFolder = home + "/Library/Group Containers"
            groupContainers = AppInventory.contents(groupContainersFolder)
        }

        /// Sizes are left at zero. Measuring takes longer than finding.
        public func related(to app: InstalledApp) -> [RelatedItem] {
            var result: [RelatedItem] = []
            let id = app.bundleID?.lowercased(), idDot = id.map { $0 + "." }
            let name = app.name.lowercased(), checkName = name.count > 2
            for entry in entries {
                if let id, let idDot, entry.stem == id || entry.stem.hasPrefix(idDot) {
                    // Preferences for one Mac only carry its ID at the end.
                    result.append(RelatedItem(
                        path: entry.path, evidence: .certain, reason: "Named after the app's ID", size: 0
                    ))
                } else if checkName, entry.isLikelyFolder, entry.stem == name {
                    result.append(RelatedItem(
                        path: entry.path, evidence: .likely,
                        reason: entry.isMine ? "Has the app's name" : "Has the app's name, for all users", size: 0
                    ))
                }
            }
            let groups = AppInventory.declaredGroups(of: app.path)
            if !groups.isEmpty {
                for item in groupContainers where groups.contains(item) {
                    result.append(RelatedItem(
                        path: groupContainersFolder + "/" + item, evidence: .shared,
                        reason: "Shared with other apps of the same developer", size: 0
                    ))
                }
            }
            return result
        }
    }

    /// Sizes are left at zero. Measuring takes longer than finding.
    public static func related(to app: InstalledApp, home: String = NSHomeDirectory()) -> [RelatedItem] {
        LibraryIndex(home: home).related(to: app)
    }

    /// Shared folders the app was signed to use.
    private static func declaredGroups(of path: String) -> Set<String> {
        var code: SecStaticCode?, info: CFDictionary?
        let flags = SecCSFlags(rawValue: kSecCSSigningInformation)
        guard SecStaticCodeCreateWithPath(URL(filePath: path) as CFURL, [], &code) == errSecSuccess, let code,
              SecCodeCopySigningInformation(code, flags, &info) == errSecSuccess,
              let rights = (info as? [CFString: Any])?[kSecCodeInfoEntitlementsDict] as? [String: Any]
        else { return [] }
        return Set(rights["com.apple.security.application-groups"] as? [String] ?? [])
    }

    // MARK: Intel

    /// Places outside of apps where programs and plug-ins live. System Settings lists apps only.
    static func looseFolders(home: String) -> [(path: String, kind: IntelItem.Kind)] {
        var result: [(String, IntelItem.Kind)] = []
        for library in ["/Library", home + "/Library"] {
            for folder in [
                "Audio/Plug-Ins/Components", "Audio/Plug-Ins/VST", "Audio/Plug-Ins/VST3", "Audio/Plug-Ins/HAL",
                "QuickLook", "Internet Plug-Ins", "PreferencePanes", "Screen Savers", "Input Methods", "ColorPickers",
                "Spotlight", "Services", "Application Support/Avid/Audio/Plug-Ins",
            ] {
                result.append((library + "/" + folder, .plugin))
            }
        }
        for folder in [
            "/usr/local/bin",
            "/opt/homebrew/bin",
            home + "/bin",
            home + "/.local/bin",
            home + "/.cargo/bin",
            home + "/go/bin",
            "/Library/PrivilegedHelperTools",
        ] {
            result.append((folder, .tool))
        }
        return result
    }

    public static func intelItems(
        apps: [InstalledApp], home: String = NSHomeDirectory(), isCancelled: @escaping @Sendable () -> Bool = { false }
    ) -> [IntelItem] {
        var result: [IntelItem] = []
        // Scan apps in parallel across a bounded worker pool, preserving deterministic app order.
        let perApp = scanAppsInParallel(apps, isCancelled: isCancelled)
        if isCancelled() { return [] }
        for list in perApp {
            result += list
        }
        var seen: Set<String> = []
        for (folder, kind) in looseFolders(home: home) {
            for name in contents(folder) where !name.hasPrefix(".") {
                if isCancelled() { return [] }
                let path = (folder + "/" + name as NSString).resolvingSymlinksInPath
                // Tools inside an app were looked at with the app.
                guard !path.contains(".app/"), seen.insert(path).inserted else { continue }
                if isFolder(path) {
                    if let program = programs(in: path, isCancelled: isCancelled).first {
                        result.append(IntelItem(path: kind == .plugin ? path : program, kind: kind))
                    }
                } else if MachO.architectures(of: path)?.isIntelOnly == true {
                    result.append(IntelItem(path: path, kind: kind))
                }
            }
        }
        return result
    }

    private static func scanAppsInParallel(
        _ apps: [InstalledApp], isCancelled: @escaping @Sendable () -> Bool
    ) -> [[IntelItem]] {
        let count = apps.count
        guard count > 0 else { return [] }
        let slots = Mutex([[IntelItem]](repeating: [], count: count))
        let nextIndex = Atomic<Int>(0)
        let workers = min(6, count)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "ggez.intel.scan", qos: .utility, attributes: .concurrent)
        for _ in 0 ..< workers {
            group.enter()
            queue.async {
                defer { group.leave() }
                while true {
                    if isCancelled() { return }
                    let index = nextIndex.wrappingAdd(1, ordering: .relaxed).oldValue
                    if index >= count { return }
                    let app = apps[index]
                    let found: [IntelItem] = if app.architectures.isIntelOnly {
                        [IntelItem(path: app.path, kind: .app)]
                    } else if !Signature.isApple(app.path) {
                        programs(in: app.path, isCancelled: isCancelled).map { IntelItem(
                            path: $0, kind: .part(of: app.path)
                        ) }
                    } else {
                        []
                    }
                    if !found.isEmpty { slots.withLock { $0[index] = found } }
                }
            }
        }
        group.wait()
        return slots.withLock(\.self)
    }

    /// Intel-only programs and libraries somewhere inside a folder.
    private static func programs(in folder: String, isCancelled: () -> Bool) -> [String] {
        var result: [String] = [], looked = 0
        let folderLen = folder.utf8.count
        folder.withCString { start in
            var list: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: start), nil]
            guard let walk = fts_open(&list, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return }
            defer { fts_close(walk) }
            while let entry = fts_read(walk) {
                looked += 1
                if looked & 255 == 0, isCancelled() { return }
                guard Int32(entry.pointee.fts_info) == FTS_F, let info = entry.pointee.fts_statp else { continue }
                let isExec = info.pointee.st_mode & 0o111 != 0
                if !isExec {
                    // Check library extension directly on fts_name before allocating any String.
                    let nameLen = Int(entry.pointee.fts_namelen)
                    let isLibrary = withUnsafePointer(to: &entry.pointee.fts_name) { field in
                        field.withMemoryRebound(to: UInt8.self, capacity: nameLen + 1) { ptr in
                            hasLibraryExtension(ptr, length: nameLen)
                        }
                    }
                    guard isLibrary else { continue }
                }
                let path = String(cString: entry.pointee.fts_path)
                guard !isSpare(path.utf8.dropFirst(folderLen)),
                      MachO.architectures(of: path)?.isIntelOnly == true else { continue }
                result.append(path)
            }
        }
        return result
    }

    private static func hasLibraryExtension(_ name: UnsafePointer<UInt8>, length: Int) -> Bool {
        var dot = length - 1
        while dot >= 0, name[dot] != UInt8(ascii: ".") {
            dot -= 1
        }
        guard dot >= 0 else { return false }
        let extStart = dot + 1
        let extLen = length - extStart
        func matches(_ target: StaticString) -> Bool {
            target.withUTF8Buffer { needle in
                for i in 0 ..< extLen where name[extStart + i] != needle[i] {
                    return false
                }
                return true
            }
        }
        return switch extLen {
        case 2: matches("so")
        case 4: matches("node")
        case 5: matches("dylib")
        case 6: matches("bundle")
        default: false
        }
    }

    /// Native apps often carry parts for Intel Macs that they never use on this one, and support files
    /// for older versions of macOS. Those aren't a reason to worry.
    static func isSpare(_ path: String) -> Bool {
        isSpare(path.utf8[...])
    }

    private static func isSpare(_ utf8: String.UTF8View.SubSequence) -> Bool {
        let needles: [StaticString] = ["x64", "x86_64", "x86-64", "avx", "sse4", "simulator", "/libswift", "rosetta"]
        return needles.contains { needle in containsCaseInsensitiveASCII(utf8, needle) }
    }

    private static func containsCaseInsensitiveASCII(
        _ haystack: String.UTF8View.SubSequence, _ needle: StaticString
    ) -> Bool {
        let nLen = needle.utf8CodeUnitCount
        guard haystack.count >= nLen else { return false }
        return needle.withUTF8Buffer { nBuf in
            var idx = haystack.startIndex
            let lastStart = haystack.index(haystack.endIndex, offsetBy: -nLen)
            while idx <= lastStart {
                var cur = idx, match = true
                for j in 0 ..< nLen {
                    var b = haystack[cur]
                    if b >= 65, b <= 90 { b += 32 }
                    if b != nBuf[j] {
                        match = false
                        break
                    }
                    cur = haystack.index(after: cur)
                }
                if match { return true }
                idx = haystack.index(after: idx)
            }
            return false
        }
    }

    // MARK: Files

    static func contents(_ folder: String) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted()
    }

    private static func isFolder(_ path: String) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) && isFolder.boolValue
    }

    private static func isLink(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFLNK
    }
}
