import Foundation
import ProcessKit

/// Something that macOS starts without being asked each time.
public struct StartupItem: Codable, Sendable, Hashable, Identifiable {
    public enum Scope: String, Codable, Sendable {
        /// Only for this user.
        case user
        /// For whoever logs in.
        case everyone
        /// For the whole Mac, as root, even before anyone logs in.
        case system
    }

    public enum Start: Codable, Sendable, Hashable {
        case atLogin, onSchedule, whenNeeded
    }

    public var label: String
    public var scope: Scope
    /// The file that describes it.
    public var file: String
    public var program: String
    public var arguments: [String]
    public var start: Start
    public var staysRunning: Bool
    public var added: Date?
    /// The app it's inside of, or belongs to.
    public var app: String?

    // Looked up afterwards.
    public var signature = Signature.unknown
    public var isProgramMissing = false
    public var isOn = true
    public var pid: Int32?
    public var runs: Int?
    public var lastExit: Int32?

    /// The file is part of it: two files can use the same label, although only one of them counts.
    public var id: String {
        scope.rawValue + ":" + label + ":" + file
    }

    public var isFromApple: Bool {
        label.lowercased().hasPrefix("com.apple.")
    }

    /// Started over and over, and ends with an error each time.
    public var keepsFailing: Bool {
        guard let runs, let lastExit, runs >= 10, lastExit != 0 else { return false }
        return pid == nil || staysRunning
    }

    /// What launchd calls it.
    public func target(user: UInt32) -> String {
        (scope == .system ? "system/" : "gui/\(user)/") + label
    }

    /// Those inside an app are switched by the app or in System Settings.
    public var canSwitch: Bool {
        !isFromApple && !file.contains(".app/")
    }

    /// A shell or interpreter says nothing. The script it runs does.
    public var script: String? {
        let tools = ["sh", "bash", "zsh", "python3", "python", "ruby", "perl", "node", "osascript", "env"]
        guard tools.contains((program as NSString).lastPathComponent) else { return nil }
        return arguments.dropFirst().first { $0.hasPrefix("/") && $0 != program }
    }

    init?(_ list: [String: Any], file: String, scope: Scope, added: Date?) {
        guard let label = list["Label"] as? String, !label.isEmpty else { return nil }
        let arguments = list["ProgramArguments"] as? [String] ?? []
        guard var program = list["Program"] as? String ?? list["BundleProgram"] as? String ?? arguments.first
        else { return nil }
        app = StartupItems.appPath(of: file) ?? StartupItems.appPath(of: program)
        // Inside an app, places are given from the app's folder.
        if !program.hasPrefix("/"), let app { program = app + "/" + program }
        self.label = label
        self.scope = scope
        self.file = file
        self.program = program
        self.arguments = arguments
        self.added = added
        let keepAlive = list["KeepAlive"]
        staysRunning = (keepAlive as? Bool) == true || keepAlive is [String: Any]
        if list["RunAtLoad"] as? Bool == true || (keepAlive as? Bool) == true {
            start = .atLogin
        } else if list["StartInterval"] != nil || list["StartCalendarInterval"] != nil {
            start = .onSchedule
        } else {
            start = .whenNeeded
        }
    }

    public init(
        label: String, scope: Scope, file: String, program: String, arguments: [String] = [], start: Start,
        staysRunning: Bool = false, added: Date? = nil, app: String? = nil
    ) {
        self.label = label
        self.scope = scope
        self.file = file
        self.program = program
        self.arguments = arguments
        self.start = start
        self.staysRunning = staysRunning
        self.added = added
        self.app = app
    }
}

public enum StartupItems {
    static func appPath(of path: String) -> String? {
        guard let end = path.range(of: ".app/") else { return nil }
        return String(path[..<path.index(before: end.upperBound)])
    }

    /// Only the plist files on disk, without asking launchd or checking signatures.
    public static func installed(home: String = NSHomeDirectory(), apps: [String]? = nil) -> [StartupItem] {
        let apps = apps ?? AppInventory.bundles(home: home)
        return fromFiles(home: home, apps: apps).sorted {
            $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    public static func current(
        home: String = NSHomeDirectory(), apps: [String]? = nil
    ) async -> [StartupItem] {
        let apps = apps ?? AppInventory.bundles(home: home)
        var items = fromFiles(home: home, apps: apps)
        let user = getuid()
        async let userStates = Command.run("/bin/launchctl", ["print-disabled", "gui/\(user)"])
        async let systemStates = Command.run("/bin/launchctl", ["print-disabled", "system"])
        async let userDomain = Command.run("/bin/launchctl", ["print", "gui/\(user)"])
        async let systemDomain = Command.run("/bin/launchctl", ["print", "system"])

        // Check program existence and deduplicated signatures concurrently while launchctl runs.
        var missing = [Bool](repeating: false, count: items.count)
        var signTargets: [String] = []
        var uniquePaths: Set<String> = []
        for (index, item) in items.enumerated() {
            let targetPath = item.script ?? item.program
            let isMissing = item.program.hasPrefix("/") && !FileManager.default.fileExists(atPath: targetPath)
            missing[index] = isMissing
            if !isMissing, uniquePaths.insert(targetPath).inserted { signTargets.append(targetPath) }
        }
        async let signaturesTask = checkSignatures(signTargets)

        let states = await (user: disabledStates(userStates.text), system: disabledStates(systemStates.text))
        let loaded = await (
            user: userDomain.isSuccess ? loadedServices(userDomain.text) : nil,
            system: systemDomain.isSuccess ? loadedServices(systemDomain.text) : nil
        )

        // Only query launchctl print for unique targets that are actually loaded in launchd.
        var targetsToQuery: [String] = []
        var seenTargets: Set<String> = []
        for item in items {
            let domainLoaded = item.scope == .system ? loaded.system : loaded.user
            if let domainLoaded, !domainLoaded.contains(item.label) { continue }
            let target = item.target(user: user)
            if seenTargets.insert(target).inserted { targetsToQuery.append(target) }
        }

        let detailsByTarget = await queryDetails(targetsToQuery)
        let signatures = await signaturesTask

        for index in items.indices {
            let item = items[index]
            let target = item.target(user: user)
            if let found = detailsByTarget[target] {
                items[index].pid = found.pid
                items[index].runs = found.runs
                items[index].lastExit = found.lastExit
            }
            items[index].isOn = (item.scope == .system ? states.system : states.user)[item.label] ?? true
            items[index].isProgramMissing = missing[index]
            items[index].signature = missing[index] ? .unknown : (signatures[item.script ?? item.program] ?? .unknown)
        }
        return items.sorted {
            $0.label.localizedStandardCompare($1.label) == .orderedAscending
        }
    }

    private static func queryDetails(_ targets: [String]) async -> [String: Details] {
        guard !targets.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, Details).self) { group in
            var next = targets.makeIterator()
            for _ in 0 ..< min(12, targets.count) {
                if let target = next.next() {
                    group.addTask {
                        let result = await Command.run("/bin/launchctl", ["print", target], timeout: 10)
                        return (target, details(result.text))
                    }
                }
            }
            var result: [String: Details] = [:]
            result.reserveCapacity(targets.count)
            for await (target, info) in group {
                result[target] = info
                if let more = next.next() {
                    group.addTask {
                        let output = await Command.run("/bin/launchctl", ["print", more], timeout: 10)
                        return (more, details(output.text))
                    }
                }
            }
            return result
        }
    }

    private static func checkSignatures(_ paths: [String]) async -> [String: Signature] {
        guard !paths.isEmpty else { return [:] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let count = paths.count
                let results = UnsafeMutablePointer<Signature>.allocate(capacity: count)
                results.initialize(repeating: .unknown, count: count)
                defer {
                    results.deinitialize(count: count)
                    results.deallocate()
                }
                let box = SignatureBox(results)
                DispatchQueue.concurrentPerform(iterations: count) { index in
                    box.pointer[index] = Signature.of(paths[index])
                }
                var map: [String: Signature] = [:]
                map.reserveCapacity(count)
                for index in 0 ..< count {
                    map[paths[index]] = results[index]
                }
                continuation.resume(returning: map)
            }
        }
    }

    private final class SignatureBox: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<Signature>
        init(_ pointer: UnsafeMutablePointer<Signature>) {
            self.pointer = pointer
        }
    }

    /// Loaded service labels from `launchctl print gui/<uid>` or `launchctl print system`.
    /// Nil if the output doesn't contain a `services = { ... }` section.
    static func loadedServices(_ text: String) -> Set<String>? {
        var inServices = false, sawServices = false
        var labels: Set<String> = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if !inServices {
                if line == "\tservices = {" {
                    inServices = true
                    sawServices = true
                }
                continue
            }
            if line == "\t}" { break }
            // Lines look like "\t\t    1013      - \tcom.apple.syncdefaultsd"
            if let tab = line.lastIndex(of: "\t") {
                let label = line[line.index(after: tab)...]
                if !label.isEmpty { labels.insert(String(label)) }
            }
        }
        return sawServices ? labels : nil
    }

    static func fromFiles(home: String, apps: [String]) -> [StartupItem] {
        var folders: [(String, StartupItem.Scope)] = [
            (home + "/Library/LaunchAgents", .user), ("/Library/LaunchAgents", .everyone),
            ("/Library/LaunchDaemons", .system),
        ]
        for app in apps {
            folders.append((app + "/Contents/Library/LaunchAgents", .user))
            folders.append((app + "/Contents/Library/LaunchDaemons", .system))
        }
        var result: [StartupItem] = []
        for (folder, scope) in folders {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for name in names.sorted() where name.hasSuffix(".plist") {
                let path = folder + "/" + name
                guard let data = FileManager.default.contents(atPath: path),
                      let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
                else { continue }
                let added = (try? FileManager.default.attributesOfItem(atPath: path))?[.creationDate] as? Date
                guard let item = StartupItem(list, file: path, scope: scope, added: added) else { continue }
                result.append(item)
            }
        }
        return result
    }

    struct Details: Equatable {
        var pid: Int32?
        var runs: Int?
        var lastExit: Int32?
    }

    /// From `launchctl print`. Only lines one level deep are about the item itself.
    static func details(_ text: String) -> Details {
        var details = Details()
        for line in text.split(separator: "\n") where line.hasPrefix("\t") && !line.hasPrefix("\t\t") {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }
            switch parts[0] {
            case "pid": details.pid = Int32(parts[1])
            case "runs": details.runs = Int(parts[1])
            // "78: EX_CONFIG" or "0".
            case "last exit code": details.lastExit = Int32(parts[1].prefix { $0.isNumber || $0 == "-" })
            default: break
            }
        }
        return details
    }

    /// From `launchctl print-disabled`: lines like `"label" => disabled`.
    static func disabledStates(_ text: String) -> [String: Bool] {
        var states: [String: Bool] = [:]
        for line in text.split(separator: "\n") {
            guard let match = line.firstMatch(of: /"(.+)" => (enabled|disabled|true|false)/) else { continue }
            // Older versions say whether it's disabled, rather than what it is.
            states[String(match.1)] = match.2 == "enabled" || match.2 == "false"
        }
        return states
    }
}
