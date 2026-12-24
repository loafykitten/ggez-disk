import Foundation
import ProcessKit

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

    /// Sizes are left at zero. Measuring takes longer than finding.
    public static func related(to app: InstalledApp, home: String = NSHomeDirectory()) -> [RelatedItem] {
        var result: [RelatedItem] = []
        let id = app.bundleID?.lowercased(), name = app.name.lowercased()
        let folders = [
            "Application Support", "Application Scripts", "Caches", "Containers", "Preferences", "HTTPStorages",
            "WebKit",
            "Saved Application State", "Logs", "LaunchAgents", "Cookies",
        ].map { home + "/Library/" + $0 } + [
            "/Library/Application Support", "/Library/Caches", "/Library/Preferences", "/Library/Logs",
            "/Library/LaunchAgents", "/Library/LaunchDaemons", "/Library/PrivilegedHelperTools",
        ]
        for folder in folders {
            let isMine = folder.hasPrefix(home)
            for item in contents(folder) {
                let lower = item.lowercased()
                var stem = lower
                for ending in [".plist", ".savedstate", ".binarycookies"] where stem.hasSuffix(ending) {
                    stem = String(stem.dropLast(ending.count))
                }
                if let id, stem == id || stem.hasPrefix(id + ".") {
                    // Preferences for one Mac only carry its ID at the end.
                    result.append(RelatedItem(
                        path: folder + "/" + item, evidence: .certain, reason: "Named after the app's ID", size: 0
                    ))
                } else if stem == name, name.count > 2,
                          ["Application Support", "Caches", "Logs"].contains((folder as NSString).lastPathComponent)
                {
                    result.append(RelatedItem(
                        path: folder + "/" + item, evidence: .likely,
                        reason: isMine ? "Has the app's name" : "Has the app's name, for all users", size: 0
                    ))
                }
            }
        }
        let groups = declaredGroups(of: app.path)
        for item in contents(home + "/Library/Group Containers") where groups.contains(item) {
            result.append(RelatedItem(
                path: home + "/Library/Group Containers/" + item, evidence: .shared,
                reason: "Shared with other apps of the same developer", size: 0
            ))
        }
        return result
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
        apps: [InstalledApp], home: String = NSHomeDirectory(), isCancelled: () -> Bool = { false }
    ) -> [IntelItem] {
        var result: [IntelItem] = []
        for app in apps {
            if isCancelled() { return [] }
            if app.architectures.isIntelOnly {
                result.append(IntelItem(path: app.path, kind: .app))
            } else if Signature.of(app.path) != .apple {
                result += programs(in: app.path, isCancelled: isCancelled).map { IntelItem(
                    path: $0,
                    kind: .part(of: app.path)
                ) }
            }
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

    /// Intel-only programs and libraries somewhere inside a folder.
    private static func programs(in folder: String, isCancelled: () -> Bool) -> [String] {
        var result: [String] = [], looked = 0
        let libraries: Set = ["dylib", "so", "node", "bundle"]
        folder.withCString { start in
            var list: [UnsafeMutablePointer<CChar>?] = [UnsafeMutablePointer(mutating: start), nil]
            guard let walk = fts_open(&list, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return }
            defer { fts_close(walk) }
            while let entry = fts_read(walk) {
                looked += 1
                if looked & 255 == 0, isCancelled() { return }
                guard Int32(entry.pointee.fts_info) == FTS_F, let info = entry.pointee.fts_statp else { continue }
                let path = String(cString: entry.pointee.fts_path)
                guard info.pointee.st_mode & 0o111 != 0 || libraries.contains((path as NSString).pathExtension)
                else { continue }
                guard !isSpare(path.dropFirst(folder.count).lowercased()),
                      MachO.architectures(of: path)?.isIntelOnly == true else { continue }
                result.append(path)
            }
        }
        return result
    }

    /// Native apps often carry parts for Intel Macs that they never use on this one, and support files
    /// for older versions of macOS. Those aren't a reason to worry.
    static func isSpare(_ path: String) -> Bool {
        ["x64", "x86_64", "x86-64", "avx", "sse4", "simulator", "/libswift", "rosetta"].contains { path.contains($0) }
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
