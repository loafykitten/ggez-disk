import Foundation

/// Something that changed on this Mac.
public struct SystemEvent: Sendable, Hashable, Identifiable {
    public enum Kind: Sendable, Hashable, CaseIterable {
        case system, app, startupItem, tool, storage, settings
    }

    public enum Change: Sendable, Hashable {
        case installed, updated, removed, appeared, grew, shrank
    }

    public var date: Date
    /// For things that were only noticed: they happened between this date and `date`.
    public var noticedAfter: Date?
    public var kind: Kind
    public var change: Change
    public var title: String
    public var detail: String
    /// Small updates macOS does by itself all the time.
    public var isRoutine: Bool
    public var path: String?

    public var id: String {
        "\(date.timeIntervalSince1970)|\(kind)|\(change)|\(title)|\(detail)|\(path ?? "")"
    }

    public init(
        date: Date, noticedAfter: Date? = nil, kind: Kind, change: Change, title: String, detail: String = "",
        isRoutine: Bool = false, path: String? = nil
    ) {
        self.date = date
        self.noticedAfter = noticedAfter
        self.kind = kind
        self.change = change
        self.title = title
        self.detail = detail
        self.isRoutine = isRoutine
        self.path = path
    }
}

/// The apps and startup items that were there at one moment.
public struct Inventory: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Hashable {
        public var id: String
        public var name: String
        public var version: String
        public var path: String

        public init(id: String, name: String, version: String, path: String) {
            self.id = id
            self.name = name
            self.version = version
            self.path = path
        }
    }

    public var date: Date
    /// The last time everything was still exactly like this.
    public var confirmed: Date
    public var apps: [Item]
    public var startupItems: [Item]

    public init(date: Date, apps: [Item], startupItems: [Item]) {
        self.date = date
        confirmed = date
        self.apps = apps
        self.startupItems = startupItems
    }

    public init(date: Date = .now, apps: [InstalledApp], startupItems: [StartupItem]) {
        self.init(
            date: date, apps: apps.map { Item(id: $0.path, name: $0.name, version: $0.version, path: $0.path) },
            startupItems: startupItems.filter { !$0.isFromApple }
                .map { Item(id: $0.id, name: $0.label, version: "", path: $0.file) }
        )
    }

    func isSame(as other: Inventory) -> Bool {
        Set(apps) == Set(other.apps) && Set(startupItems) == Set(other.startupItems)
    }

    /// What's different since `old`.
    public func events(since old: Inventory) -> [SystemEvent] {
        Self.compare(old.apps, apps, kind: .app, from: old.confirmed, to: date)
            + Self.compare(old.startupItems, startupItems, kind: .startupItem, from: old.confirmed, to: date)
    }

    private static func compare(
        _ old: [Item], _ new: [Item], kind: SystemEvent.Kind, from: Date, to: Date
    ) -> [SystemEvent] {
        let before = Dictionary(old.map { ($0.id, $0) }) { first, _ in first }
        let after = Dictionary(new.map { ($0.id, $0) }) { first, _ in first }
        func event(_ item: Item, _ change: SystemEvent.Change, _ detail: String) -> SystemEvent {
            SystemEvent(
                date: to, noticedAfter: from, kind: kind, change: change, title: item.name, detail: detail,
                path: item.path
            )
        }
        return new.compactMap { item in
            guard let earlier = before[item.id] else { return event(item, .appeared, item.version) }
            return earlier.version == item.version
                ? nil : event(item, .updated, "\(earlier.version) → \(item.version)")
        } + old.filter { after[$0.id] == nil }.map { event($0, .removed, $0.version) }
    }
}

/// Remembers inventories in one small file.
public struct InventoryStore: Sendable {
    public static let standardFile = URL.applicationSupportDirectory.appending(path: "GGEZ Disk/Inventory.json")
    static let maximum = 120
    private let file: URL

    public init(file: URL = InventoryStore.standardFile) {
        self.file = file
    }

    public func load() -> [Inventory] {
        guard let data = try? Data(contentsOf: file) else { return [] }
        var all = (try? JSONDecoder().decode([Inventory].self, from: data)) ?? []
        // Early ones left the file out of a startup item's ID.
        for index in all.indices {
            for item in all[index].startupItems.indices {
                let entry = all[index].startupItems[item]
                if !entry.id
                    .hasSuffix(":" + entry.path) { all[index].startupItems[item].id = entry.id + ":" + entry.path }
            }
        }
        return all
    }

    /// Adds an inventory if anything changed, and returns all of them, oldest first.
    @discardableResult
    public func add(_ inventory: Inventory) -> [Inventory] {
        var all = load()
        if let last = all.last, inventory.isSame(as: last) {
            all[all.count - 1].confirmed = max(last.confirmed, inventory.date)
        } else {
            all.append(inventory)
        }
        all = Array(all.suffix(Self.maximum))
        guard let data = try? JSONEncoder().encode(all) else { return all }
        let folder = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return all
    }
}

public enum Timeline {
    /// Newest first. `inventories` are oldest first.
    public static func events(
        inventories: [Inventory], startupItems: [StartupItem], installHistory: Data?, homebrew: [SystemEvent],
        settings: [SystemEvent] = []
    ) -> [SystemEvent] {
        var events = installHistory.map(installs) ?? []
        // The files say when they were made, which is better than when they were noticed.
        let dated = startupItems.filter { !$0.isFromApple }.compactMap { item in
            item.added.map {
                SystemEvent(
                    date: $0, kind: .startupItem, change: .installed, title: item.label,
                    detail: item.app.map { ($0 as NSString).lastPathComponent } ?? "", path: item.file
                )
            }
        }
        let files = Set(dated.compactMap(\.path))
        let installedByTitle = Dictionary(grouping: events.filter { $0.kind == .app }, by: \.title)
        for (old, new) in zip(inventories, inventories.dropFirst()) {
            events += new.events(since: old).filter { event in
                if event.kind == .startupItem, event.change == .appeared, let path = event.path,
                   files.contains(path) { return false }
                guard event.change != .removed, let matches = installedByTitle[event.title] else { return true }
                // The App Store and installers already told us, with the exact time.
                let earliest = (event.noticedAfter ?? event.date).addingTimeInterval(-60)
                return !matches.contains { known in known.date <= event.date && known.date >= earliest }
            }
        }
        events += dated + homebrew + settings
        var seen: Set<String> = []
        return events.filter { seen.insert($0.id).inserted }.sorted { ($0.date, $1.title) > ($1.date, $0.title) }
    }

    // MARK: Sources

    public static func installHistoryData() -> Data? {
        FileManager.default.contents(atPath: "/Library/Receipts/InstallHistory.plist")
    }

    static func installs(_ data: Data) -> [SystemEvent] {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]]
        else { return [] }
        return list.compactMap { entry in
            guard let date = entry["date"] as? Date, let name = entry["displayName"] as? String else { return nil }
            let source = entry["processName"] as? String ?? ""
            let isRoutine = entry["contentType"] as? String == "config-data" || source == "XProtectUpdateService"
                || ["XProtect", "MRTConfigData", "RosettaUpdateAuto", "Gatekeeper"].contains { name.hasPrefix($0) }
            let isSystem = isRoutine || name.hasPrefix("macOS") || name.hasPrefix("Command Line Tools") || name == "Safari"
            let how = switch source {
            case "appstoreagent", "storedownloadd": "App Store"
            case "Installer", "installer": "Installer"
            default: "Software Update"
            }
            let version = entry["displayVersion"] as? String ?? ""
            return SystemEvent(
                date: date, kind: isSystem ? .system : .app, change: .installed, title: name,
                detail: [version, how].filter { !$0.isEmpty && !name.hasSuffix(" " + $0) }.joined(separator: " · "),
                isRoutine: isRoutine
            )
        }
    }

    /// Homebrew notes when it installed each version.
    public static func homebrew(prefixes: [String] = ["/opt/homebrew", "/usr/local"]) -> [SystemEvent] {
        var events: [SystemEvent] = []
        for prefix in prefixes {
            let cellar = prefix + "/Cellar"
            for tool in AppInventory.contents(cellar) {
                for version in AppInventory.contents(cellar + "/" + tool) {
                    let folder = "\(cellar)/\(tool)/\(version)"
                    guard let data = FileManager.default.contents(atPath: folder + "/INSTALL_RECEIPT.json"),
                          let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let time = receipt["time"] as? Double
                    else { continue }
                    events.append(SystemEvent(
                        date: Date(timeIntervalSince1970: time), kind: .tool, change: .installed, title: tool,
                        detail: "\(version) · Homebrew", isRoutine: receipt["installed_on_request"] as? Bool == false,
                        path: folder
                    ))
                }
            }
        }
        return events
    }

    /// Files that change how the Mac finds other computers.
    public static func settings(files: [String] = ["/etc/hosts"]) -> [SystemEvent] {
        files.compactMap { file in
            guard let date = (try? FileManager.default
                .attributesOfItem(atPath: (file as NSString).resolvingSymlinksInPath))?[
                .modificationDate
            ] as? Date else { return nil }
            return SystemEvent(
                date: date, kind: .settings, change: .updated, title: file, path: file
            )
        }
    }
}
