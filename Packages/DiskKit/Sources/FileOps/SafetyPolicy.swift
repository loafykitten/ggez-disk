import CBulkScan
import Darwin
import DiskKit
import Foundation

/// Why an item can't be trashed, deleted or moved.
public enum Refusal: Error, Equatable, Sendable {
    case notAbsolute
    case systemItem
    case standardFolder
    case driveItself
    case containsDrive
    case containsProtected
    case alreadyInTrash
    case thisApp
    case outsideTestArea

    public var message: String {
        switch self {
        case .notAbsolute: "This item's location isn't clear."
        case .systemItem: "This belongs to macOS."
        case .standardFolder: "macOS needs this folder. You can remove things inside it."
        case .driveItself: "This is a whole drive."
        case .containsDrive: "Another drive is connected inside this folder."
        case .containsProtected: "This contains items macOS needs."
        case .alreadyInTrash: "This is in the Trash. Empty the Trash in Finder to remove it."
        case .thisApp: "This is GGEZ System itself."
        case .outsideTestArea: "Test mode only allows changes on the test drives."
        }
    }
}

/// Decides what the app may change. Asked when something is added to the Basket, and again right
/// before every operation.
public struct SafetyPolicy: Sendable {
    /// A test folder, tied to the exact folder that was there when the app started.
    private struct Area {
        var path: String
        var fileSystem: FileSystemID
        var fileID: UInt64
    }

    private let confinement: [Area]?
    private let ownApp: String
    private let homes: [String]
    private let mapper: PathMapper

    // Precomputed canonical forms of static and init-time rules so repeated checks avoid string churn.
    private let canonicalUsrLocal: String
    private let canonicalKept: Set<String>
    private let canonicalSealed: [String]
    private let canonicalHomes: [String]
    private let canonicalHomeKept: Set<String>
    private let canonicalHomeSealed: [String]
    private let canonicalOwnApp: String

    /// Off limits, along with everything inside.
    private static let sealed = [
        "/System", "/bin", "/sbin", "/usr", "/cores", "/dev", "/private/var/db", "/private/var/vm",
        "/private/var/protected", "/private/var/run", "/private/etc", "/private/preboot", "/Library/Apple",
        "/Library/Keychains", "/Library/SystemExtensions", "/Library/Updates", "/AppleInternal", "/pkg",
    ]
    /// The folder itself is off limits, but not its contents.
    private static let kept = [
        "/", "/Users", "/Applications", "/Applications/Utilities", "/Library", "/Library/Application Support",
        "/Library/Caches", "/Library/Preferences", "/Library/LaunchDaemons", "/Library/LaunchAgents",
        "/Library/Frameworks", "/Library/Extensions", "/opt", "/opt/homebrew", "/private", "/private/tmp",
        "/private/var", "/private/var/folders", "/private/var/log", "/private/var/root", "/Volumes", "/usr/local",
        "/tmp", "/var", "/etc", "/Users/Shared",
    ]
    /// Inside each home folder: the folder itself is off limits, but not its contents.
    private static let keptInHome = [
        "", "/Applications", "/Desktop", "/Documents", "/Downloads", "/Library", "/Movies", "/Music", "/Pictures",
        "/Public", "/.Trash", "/.ssh", "/Library/Application Support", "/Library/Caches", "/Library/Containers",
        "/Library/Group Containers", "/Library/Preferences", "/Library/Mobile Documents",
        "/Library/Mobile Documents/com~apple~CloudDocs", "/Library/CloudStorage", "/Library/Mail",
        "/Library/Messages", "/Library/Accounts", "/Library/LaunchAgents", "/Library/Developer",
    ]
    private static let sealedInHome = ["/Library/Keychains"]
    /// Kept by macOS at the top of every drive.
    private static let sealedOnDrive = [
        ".Spotlight-V100", ".fseventsd", ".DocumentRevisions-V100", ".TemporaryItems", ".vol",
        ".com.apple.timemachine.donotpresent", "Backups.backupdb",
    ]
    private static let canonicalKeptInHomeSuffixes: Set<String> = Set(keptInHome.map { $0.lowercased() })
    private static let canonicalSealedInHomeSuffixes: [String] = sealedInHome.map { $0.lowercased() }
    private static let canonicalSealedOnDrive: Set<String> = Set(sealedOnDrive.map { $0.lowercased() })

    /// Snapshot of mount points and app location for fast batch filtering of UI display lists.
    /// Never used for actual file operations, which always query the file system live.
    public struct DisplayFilter: Sendable {
        let policy: SafetyPolicy
        let mounts: [String]
        let nestedMounts: [String]
        let rootMount: String?
        let runningApp: String?

        public func allows(_ path: String) -> Bool {
            policy.refusal(for: path, snapshot: self) == nil
        }
    }

    /// `confinement`: when set, nothing outside these folders may be changed. If any of them is
    /// empty or invalid, nothing may be changed at all.
    public init(
        confinement: [String]? = nil, ownApp: String? = nil, homes: [String]? = nil, mapper: PathMapper = .system
    ) {
        self.mapper = mapper
        let resolvedOwnApp = ownApp ?? Bundle.main.bundlePath
        let resolvedHomes = homes ?? Self.accountHomes()
        self.ownApp = resolvedOwnApp
        self.homes = resolvedHomes
        self.confinement = confinement.map { paths in
            let areas = paths.compactMap { path -> Area? in
                guard !path.isEmpty, let resolved = Self.resolved(path), resolved != "/" else { return nil }
                return Self.area(resolved)
            }
            return areas.count == paths.count ? areas : []
        }

        func canon(_ path: String) -> String {
            Self.canonicalize(path, mapper: mapper)
        }
        canonicalUsrLocal = canon("/usr/local")
        canonicalKept = Set(Self.kept.map(canon))
        canonicalSealed = Self.sealed.map(canon)
        canonicalHomes = resolvedHomes.map(canon)
        var homeKept = Set<String>()
        var homeSealed: [String] = []
        for home in resolvedHomes {
            for suffix in Self.keptInHome {
                homeKept.insert(canon(home + suffix))
            }
            for suffix in Self.sealedInHome {
                homeSealed.append(canon(home + suffix))
            }
        }
        canonicalHomeKept = homeKept
        canonicalHomeSealed = homeSealed
        canonicalOwnApp = canon(resolvedOwnApp)
    }

    /// Creates a short-lived filter for UI ranking/cleanup queries on one scanned tree.
    public func makeDisplayFilter(forRoot rootPath: String) -> DisplayFilter {
        var info = statfs()
        let rootMount: String? = statfs(rootPath, &info) == 0 ? canonical(Self.mountPoint(of: info)) : nil
        let mounts = Self.mountPoints().map(canonical).sorted { $0.utf8.count > $1.utf8.count }
        let nestedMounts = rootMount.map { root in mounts.filter { isInside($0, root) } } ?? []
        let app = Self.runningApp().map(canonical)
        return DisplayFilter(
            policy: self, mounts: mounts, nestedMounts: nestedMounts, rootMount: rootMount, runningApp: app
        )
    }

    private static func area(_ path: String) -> Area? {
        var info = stat(), system = statfs()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, statfs(path, &system) == 0 else { return nil }
        return Area(
            path: path, fileSystem: FileSystemID(first: system.f_fsid.val.0, second: system.f_fsid.val.1),
            fileID: info.st_ino
        )
    }

    /// Home folders can be anywhere, such as on an external drive.
    private static func accountHomes() -> [String] {
        var homes = [NSHomeDirectory()]
        setpwent()
        defer { endpwent() }
        while let entry = getpwent() {
            if entry.pointee.pw_uid >= 500, entry.pointee.pw_uid < 0x7FFF_FFFF, let home = entry.pointee.pw_dir {
                homes.append(String(cString: home))
            }
        }
        return homes.filter { $0.hasPrefix("/") && $0 != "/" }
    }

    /// Returns why the item can't be touched, or nil if it can.
    public func refusal(for path: String) -> Refusal? {
        refusal(for: path, snapshot: nil)
    }

    private func refusal(for path: String, snapshot: DisplayFilter?) -> Refusal? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.contains("\0"), path == "/" || !path.hasSuffix("/"),
              !parts.dropFirst().contains(where: { $0 == "." || $0 == ".." }),
              path == "/" || !parts.dropFirst().contains("")
        else { return .notAbsolute }

        // Everything below compares one spelling, ignoring case and accents' encodings.
        let item = canonical(path)
        if let refusal = driveRefusal(path, item: item, snapshot: snapshot) { return refusal }

        if let refusal = trashRefusal(item) { return refusal }
        if canonicalKept.contains(item) { return .standardFolder }
        for sealed in canonicalSealed {
            // Below /usr/local is the user's, although /usr is not.
            if item == sealed || isInside(item, sealed), !isInside(item, canonicalUsrLocal) { return .systemItem }
            if isInside(sealed, item) { return .containsProtected }
        }
        if let refusal = homeRefusal(item) { return refusal }

        // The app may have been moved in Finder since it started.
        if !canonicalOwnApp.isEmpty,
           item == canonicalOwnApp || isInside(item, canonicalOwnApp) || isInside(canonicalOwnApp, item)
        {
            return .thisApp
        }
        let liveApp = snapshot != nil ? snapshot?.runningApp : Self.runningApp().map(canonical)
        if let app = liveApp, !app.isEmpty, app != canonicalOwnApp,
           item == app || isInside(item, app) || isInside(app, item)
        {
            return .thisApp
        }
        return confinementRefusal(path)
    }

    /// Whether files may be put into this existing folder.
    public func refusal(forDestination folder: String) -> Refusal? {
        guard folder.hasPrefix("/"), !folder.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return .notAbsolute }
        let item = canonical(folder)
        for sealed in canonicalSealed
            where (item == sealed || isInside(item, sealed)) && !isInside(item, canonicalUsrLocal)
        {
            return .systemItem
        }
        if let refusal = trashRefusal(item) { return refusal }
        return confinementRefusal(folder, allowRoot: true)
    }

    // MARK: Rules

    private func driveRefusal(_ path: String, item: String, snapshot: DisplayFilter?) -> Refusal? {
        if item.hasPrefix("/volumes/"), !item.utf8.dropFirst(9).contains(UInt8(ascii: "/")) { return .driveItself }
        let mount: String
        let mounts: [String]
        if let snapshot {
            mounts = snapshot.mounts
            if let rootMount = snapshot.rootMount, item == rootMount || isInside(item, rootMount),
               !snapshot.nestedMounts.contains(where: { item == $0 || isInside(item, $0) })
            {
                mount = rootMount
            } else {
                var info = statfs()
                guard statfs(path, &info) == 0 else {
                    return path.split(separator: "/").count <= 1 ? .driveItself : nil
                }
                mount = canonical(Self.mountPoint(of: info))
            }
        } else {
            var info = statfs()
            guard statfs(path, &info) == 0 else {
                // Gone or unreadable. The operation itself will report that.
                return path.split(separator: "/").count <= 1 ? .driveItself : nil
            }
            mount = canonical(Self.mountPoint(of: info))
            mounts = Self.mountPoints().map(canonical)
        }
        if item == mount { return item == "/" ? .standardFolder : .driveItself }
        for other in mounts where isInside(other, item) {
            // The Data volume is "inside" /System/Volumes, which has its own rule.
            return .containsDrive
        }
        if isInside(item, mount) {
            let utf8 = item.utf8
            let start = utf8.index(utf8.startIndex, offsetBy: mount == "/" ? 1 : mount.utf8.count + 1)
            let rest = utf8[start...]
            let end = rest.firstIndex(of: UInt8(ascii: "/")) ?? rest.endIndex
            if let first = String(rest[..<end]), Self.canonicalSealedOnDrive.contains(first) {
                return .systemItem
            }
        }
        return nil
    }

    private func trashRefusal(_ item: String) -> Refusal? {
        for part in item.split(separator: "/") where part == ".trash" || part == ".trashes" {
            return .alreadyInTrash
        }
        return nil
    }

    private func homeRefusal(_ item: String) -> Refusal? {
        for home in canonicalHomes where isInside(home, item) {
            return .containsProtected
        }
        if canonicalHomeKept.contains(item) { return .standardFolder }
        for sealed in canonicalHomeSealed where item == sealed || isInside(item, sealed) {
            return .systemItem
        }
        if item.hasPrefix("/users/") {
            let afterUsers = item.dropFirst(7)
            if let slash = afterUsers.firstIndex(of: "/") {
                let suffix = String(afterUsers[slash...])
                if Self.canonicalKeptInHomeSuffixes.contains(suffix) { return .standardFolder }
                for sealed in Self.canonicalSealedInHomeSuffixes where suffix == sealed || isInside(suffix, sealed) {
                    return .systemItem
                }
            } else if !afterUsers.isEmpty {
                return .standardFolder
            }
        }
        return nil
    }

    private func confinementRefusal(_ path: String, allowRoot: Bool = false) -> Refusal? {
        guard let confinement else { return nil }
        // Links are resolved, so a path can't lead somewhere else.
        guard let folder = Self.resolved(allowRoot ? path : (path as NSString).deletingLastPathComponent),
              let here = Self.area(folder)
        else { return .outsideTestArea }
        for area in confinement where folder == area.path || folder.hasPrefix(area.path + "/") {
            // Still the same folder on the same drive as when the app started?
            guard let now = Self.area(area.path), now.fileID == area.fileID, now.fileSystem == area.fileSystem,
                  here.fileSystem == area.fileSystem
            else { continue }
            return nil
        }
        return .outsideTestArea
    }

    // MARK: Helpers

    private func canonical(_ path: String) -> String {
        Self.canonicalize(path, mapper: mapper)
    }

    private static func canonicalize(_ path: String, mapper: PathMapper) -> String {
        let mapped = mapper.finderPath(path)
        var hasUpper = false
        var isASCII = true
        for byte in mapped.utf8 {
            if byte >= 0x80 {
                isASCII = false
                break
            }
            if byte >= 0x41, byte <= 0x5A { hasUpper = true }
        }
        guard isASCII else {
            // Normalize after lowercasing too: e.g. "J\u{030C}" lowercases to "j\u{030C}" which composes to "\u{01F0}".
            return mapped.precomposedStringWithCanonicalMapping.lowercased().precomposedStringWithCanonicalMapping
        }
        if !hasUpper { return mapped }
        return String(unsafeUninitializedCapacity: mapped.utf8.count) { buffer in
            var i = 0
            for byte in mapped.utf8 {
                buffer[i] = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
                i += 1
            }
            return i
        }
    }

    private func isInside(_ path: String, _ folder: String) -> Bool {
        if folder == "/" { return path != "/" }
        let pathUTF8 = path.utf8, folderUTF8 = folder.utf8
        guard pathUTF8.count > folderUTF8.count else { return false }
        var pi = pathUTF8.startIndex, fi = folderUTF8.startIndex
        while fi != folderUTF8.endIndex {
            if pathUTF8[pi] != folderUTF8[fi] { return false }
            pathUTF8.formIndex(after: &pi)
            folderUTF8.formIndex(after: &fi)
        }
        return pathUTF8[pi] == UInt8(ascii: "/")
    }

    /// Where the running app is now, even if it was moved or renamed.
    private static func runningApp() -> String? {
        var buffer = [CChar](repeating: 0, count: Int(4 * MAXPATHLEN))
        guard proc_pidpath(getpid(), &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(decoding: buffer.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        guard let end = path.range(of: ".app/", options: .caseInsensitive) else { return nil }
        return String(path[..<end.upperBound].dropLast())
    }

    private static func resolved(_ path: String) -> String? {
        guard let result = realpath(path, nil) else { return nil }
        defer { free(result) }
        return String(cString: result)
    }

    private static func mountPoint(of info: statfs) -> String {
        withUnsafeBytes(of: info.f_mntonname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func mountPoints() -> [String] {
        let count = getfsstat(nil, 0, MNT_NOWAIT)
        guard count > 0 else { return [] }
        let empty = statfs()
        var list = Array(repeating: empty, count: Int(count) + 8)
        let found = getfsstat(&list, Int32(list.count * MemoryLayout<statfs>.stride), MNT_NOWAIT)
        return list.prefix(Int(max(0, found))).map(mountPoint)
    }
}
