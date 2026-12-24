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
        case .thisApp: "This is GGEZ Disk itself."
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

    /// `confinement`: when set, nothing outside these folders may be changed. If any of them is
    /// empty or invalid, nothing may be changed at all.
    public init(
        confinement: [String]? = nil, ownApp: String? = nil, homes: [String]? = nil, mapper: PathMapper = .system
    ) {
        self.mapper = mapper
        self.ownApp = ownApp ?? Bundle.main.bundlePath
        self.homes = homes ?? Self.accountHomes()
        self.confinement = confinement.map { paths in
            let areas = paths.compactMap { path -> Area? in
                guard !path.isEmpty, let resolved = Self.resolved(path), resolved != "/" else { return nil }
                return Self.area(resolved)
            }
            return areas.count == paths.count ? areas : []
        }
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
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard path.hasPrefix("/"), !path.contains("\0"), path == "/" || !path.hasSuffix("/"),
              !parts.dropFirst().contains(where: { $0 == "." || $0 == ".." }),
              path == "/" || !parts.dropFirst().contains("")
        else { return .notAbsolute }

        if let refusal = driveRefusal(path) { return refusal }

        // Everything below compares one spelling, ignoring case and accents' encodings.
        let item = canonical(path)
        if let refusal = trashRefusal(item) { return refusal }
        if Self.kept.contains(where: { canonical($0) == item }) { return .standardFolder }
        for sealed in Self.sealed.map(canonical) {
            // Below /usr/local is the user's, although /usr is not.
            if item == sealed || isInside(item, sealed), !isInside(item, canonical("/usr/local")) { return .systemItem }
            if isInside(sealed, item) { return .containsProtected }
        }
        if let refusal = homeRefusal(item) { return refusal }

        // The app may have been moved in Finder since it started.
        for app in [ownApp, Self.runningApp()].compactMap(\.self).map(canonical) where !app.isEmpty {
            if item == app || isInside(item, app) || isInside(app, item) { return .thisApp }
        }
        return confinementRefusal(path)
    }

    /// Whether files may be put into this existing folder.
    public func refusal(forDestination folder: String) -> Refusal? {
        guard folder.hasPrefix("/"), !folder.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
        else { return .notAbsolute }
        let item = canonical(folder)
        for sealed in Self.sealed.map(canonical)
            where (item == sealed || isInside(item, sealed)) && !isInside(item, canonical("/usr/local"))
        {
            return .systemItem
        }
        if let refusal = trashRefusal(item) { return refusal }
        return confinementRefusal(folder, allowRoot: true)
    }

    // MARK: Rules

    private func driveRefusal(_ path: String) -> Refusal? {
        let item = canonical(path)
        if item.hasPrefix("/volumes/"), item.split(separator: "/").count == 2 { return .driveItself }
        var info = statfs()
        guard statfs(path, &info) == 0 else {
            // Gone or unreadable. The operation itself will report that.
            return path.split(separator: "/").count <= 1 ? .driveItself : nil
        }
        let mount = canonical(Self.mountPoint(of: info))
        if item == mount { return item == "/" ? .standardFolder : .driveItself }
        for other in Self.mountPoints() where isInside(canonical(other), item) {
            // The Data volume is "inside" /System/Volumes, which has its own rule.
            return .containsDrive
        }
        let top = isInside(item, mount) ? String(item.dropFirst(mount == "/" ? 1 : mount.count + 1)) : ""
        let first = top.split(separator: "/").first.map(String.init) ?? ""
        return Self.sealedOnDrive.contains { $0.lowercased() == first } ? .systemItem : nil
    }

    private func trashRefusal(_ item: String) -> Refusal? {
        let parts = item.split(separator: "/")
        return parts.contains(".trash") || parts.contains(".trashes") ? .alreadyInTrash : nil
    }

    private func homeRefusal(_ item: String) -> Refusal? {
        let parts = item.split(separator: "/")
        var candidates = homes.map(canonical)
        if parts.count >= 2, parts[0] == "users" { candidates.append("/users/" + parts[1]) }
        for home in candidates {
            if isInside(home, item) { return .containsProtected }
            if Self.keptInHome.contains(where: { canonical(home + $0) == item }) { return .standardFolder }
            for sealed in Self.sealedInHome.map({ canonical(home + $0) }) {
                if item == sealed || isInside(item, sealed) { return .systemItem }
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
        mapper.finderPath(path).precomposedStringWithCanonicalMapping.lowercased()
    }

    private func isInside(_ path: String, _ folder: String) -> Bool {
        folder == "/" ? path != "/" : path.hasPrefix(folder + "/")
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
