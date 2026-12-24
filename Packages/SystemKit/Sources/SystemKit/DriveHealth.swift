import Foundation
import IOKit
import ProcessKit

/// A physical drive, as opposed to the volumes on it.
public struct PhysicalDrive: Sendable, Hashable, Identifiable {
    /// Such as "disk0".
    public var id: String
    public var name: String
    public var capacity: Int64
    public var isInternal: Bool
    public var isSolidState: Bool
    public var connection: String
    /// What the drive says about itself. Many USB cases don't pass this on.
    public var wear: Wear?
    /// The drive's own verdict. Nil if it doesn't give one.
    public var isFailing: Bool?
    public var link: USBLink?
    public var volumes: [String]

    public struct Wear: Sendable, Hashable {
        /// How much of its rated life is used. Can go above 100.
        public var percentUsed: Int
        public var spare: Int?
        public var spareLimit: Int?
        public var bytesWritten: Int64?
        public var hoursOn: Int?
        public var errors: Int?
        public var unsafeShutdowns: Int?
        public var celsius: Int?

        public init(
            percentUsed: Int, spare: Int? = nil, spareLimit: Int? = nil, bytesWritten: Int64? = nil,
            hoursOn: Int? = nil,
            errors: Int? = nil, unsafeShutdowns: Int? = nil, celsius: Int? = nil
        ) {
            self.percentUsed = percentUsed
            self.spare = spare
            self.spareLimit = spareLimit
            self.bytesWritten = bytesWritten
            self.hoursOn = hoursOn
            self.errors = errors
            self.unsafeShutdowns = unsafeShutdowns
            self.celsius = celsius
        }

        public var needsAttention: Bool {
            percentUsed >= 90 || (errors ?? 0) > 0 || (spare ?? 100) < (spareLimit ?? 0)
        }
    }

    public struct USBLink: Sendable, Hashable {
        public var bitsPerSecond: Int64
        /// The USB version the device says it's made for, such as 3.2.
        public var version: Double

        public init(bitsPerSecond: Int64, version: Double) {
            self.bitsPerSecond = bitsPerSecond
            self.version = version
        }

        /// Connected the way drives were twenty years ago, about 40 MB per second at best.
        public var isSlow: Bool {
            bitsPerSecond <= 480_000_000
        }

        /// Devices that know USB 3 say 2.1 when they had to fall back to an older connection.
        public var couldBeFaster: Bool {
            isSlow && version > 2.05
        }
    }

    public init(
        id: String, name: String, capacity: Int64, isInternal: Bool, isSolidState: Bool, connection: String,
        wear: Wear? = nil, isFailing: Bool? = nil, link: USBLink? = nil, volumes: [String] = []
    ) {
        self.id = id
        self.name = name
        self.capacity = capacity
        self.isInternal = isInternal
        self.isSolidState = isSolidState
        self.connection = connection
        self.wear = wear
        self.isFailing = isFailing
        self.link = link
        self.volumes = volumes
    }
}

public struct BackupState: Sendable, Hashable {
    /// Names of the drives Time Machine backs up to. Empty if it isn't set up.
    public var destinations: [String]
    public var history: History

    public enum History: Sendable, Hashable {
        /// `isComplete`: every destination was understood. Otherwise there may be a later one.
        case last(Date, isComplete: Bool)
        case noneYet
        /// Reading it needs Full Disk Access.
        case noAccess
        /// The notes are there, but don't say it in a way we know.
        case unclear
    }

    public init(destinations: [String], history: History) {
        self.destinations = destinations
        self.history = history
    }
}

/// A saved state of the startup drive, kept by Time Machine on the drive itself.
public struct LocalSnapshot: Sendable, Hashable, Identifiable {
    /// The snapshot's own ID. Its date isn't enough: other drives can have one from the same second.
    public var id: UUID
    public var date: Date

    public init(id: UUID, date: Date) {
        self.id = id
        self.date = date
    }
}

public enum DriveHealth {
    public static func drives() async -> [PhysicalDrive] {
        async let physical = Command.run("/usr/sbin/diskutil", ["list", "-plist", "physical"])
        async let everything = Command.run("/usr/sbin/diskutil", ["list", "-plist"])
        let disks = await (list(physical.data)["WholeDisks"] as? [String] ?? [])
        let volumes = await volumes(in: list(everything.data))
        return await withTaskGroup(of: PhysicalDrive?.self) { group in
            for disk in disks {
                group.addTask {
                    let info = await Command.run("/usr/sbin/diskutil", ["info", "-plist", disk], timeout: 40)
                    var drive = drive(disk, list(info.data))
                    drive?.link = usbLink(of: disk)
                    drive?.volumes = volumes[disk] ?? []
                    return drive
                }
            }
            var result: [PhysicalDrive] = []
            for await drive in group {
                if let drive { result.append(drive) }
            }
            return result.sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
        }
    }

    private static func list(_ data: Data) -> [String: Any] {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] ?? [:]
    }

    static func drive(_ id: String, _ info: [String: Any]) -> PhysicalDrive? {
        guard let capacity = (info["TotalSize"] ?? info["Size"]) as? Int64, capacity > 0 else { return nil }
        let name = (info["MediaName"] as? String ?? info["IORegistryEntryName"] as? String ?? id)
        let status = info["SMARTStatus"] as? String
        return PhysicalDrive(
            id: id, name: name.trimmingCharacters(in: .whitespaces), capacity: capacity,
            isInternal: info["Internal"] as? Bool ?? false, isSolidState: info["SolidState"] as? Bool ?? false,
            connection: connection(info["BusProtocol"] as? String ?? ""),
            wear: (info["SMARTDeviceSpecificKeysMayVaryNotGuaranteed"] as? [String: Any]).flatMap(wear),
            isFailing: status == "Verified" ? false : status == "Failing" ? true : nil
        )
    }

    private static func connection(_ bus: String) -> String {
        switch bus {
        case "Apple Fabric": "Built in"
        case "PCI-Express": "Thunderbolt or PCIe"
        case "": "Unknown connection"
        default: bus
        }
    }

    static func wear(_ keys: [String: Any]) -> PhysicalDrive.Wear? {
        func number(_ key: String) -> Int? {
            (keys[key] ?? keys[key + "_0"]) as? Int
        }
        guard let used = number("PERCENTAGE_USED") else { return nil }
        // Counted in blocks of 1,000 × 512 bytes.
        let written = number("DATA_UNITS_WRITTEN").flatMap { units -> Int64? in
            let (bytes, overflow) = Int64(units).multipliedReportingOverflow(by: 512_000)
            return overflow || units < 0 ? nil : bytes
        }
        // In kelvin. Zero means it isn't known.
        let kelvin = number("TEMPERATURE") ?? 0
        return PhysicalDrive.Wear(
            percentUsed: used, spare: number("AVAILABLE_SPARE"), spareLimit: number("AVAILABLE_SPARE_THRESHOLD"),
            bytesWritten: written, hoursOn: number("POWER_ON_HOURS"), errors: number("MEDIA_ERRORS"),
            unsafeShutdowns: number("UNSAFE_SHUTDOWNS"), celsius: (200 ... 450).contains(kelvin) ? kelvin - 273 : nil
        )
    }

    /// Names of the mounted volumes on each physical drive.
    static func volumes(in list: [String: Any]) -> [String: [String]] {
        var result: [String: [String]] = [:]
        func whole(_ part: String) -> String {
            // "disk0s2" is part of "disk0".
            String(part.prefix(4) + part.dropFirst(4).prefix { $0.isNumber })
        }
        for disk in list["AllDisksAndPartitions"] as? [[String: Any]] ?? [] {
            guard let id = disk["DeviceIdentifier"] as? String else { continue }
            let stores = (disk["APFSPhysicalStores"] as? [[String: Any]])?
                .compactMap { $0["DeviceIdentifier"] as? String }
            let parts = (disk["APFSVolumes"] as? [[String: Any]] ?? []) + (disk["Partitions"] as? [[String: Any]] ?? [])
            for part in parts {
                guard let name = part["VolumeName"] as? String, let place = part["MountPoint"] as? String,
                      place == "/" || place.hasPrefix("/Volumes/")
                else { continue }
                result[whole(stores?.first ?? id), default: []].append(name)
            }
        }
        return result
    }

    /// How fast the drive's USB connection is right now. Nil if it isn't a USB drive.
    static func usbLink(of disk: String) -> PhysicalDrive.USBLink? {
        let matching = IOServiceMatching("IOMedia") as NSMutableDictionary
        matching["BSD Name"] = disk
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        func property(_ key: String) -> Int64? {
            let options = IOOptionBits(kIORegistryIterateParents | kIORegistryIterateRecursively)
            return (IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, key as CFString, kCFAllocatorDefault, options
            ) as? NSNumber)?.int64Value
        }
        guard let speed = property("UsbLinkSpeed"), let code = property("bcdUSB") else { return nil }
        // 0x0320 is version 3.2.
        return PhysicalDrive.USBLink(bitsPerSecond: speed, version: Double(code >> 8) + Double((code >> 4) & 15) / 10)
    }

    // MARK: Backups

    /// Nil if Time Machine couldn't be asked.
    public static func backup() async -> BackupState? {
        let output = await Command.run("/usr/bin/tmutil", ["destinationinfo", "-X"])
        guard output.isSuccess,
              let info = (try? PropertyListSerialization.propertyList(from: output.data, format: nil)) as? [String: Any]
        else { return nil }
        // Without any, the list isn't there. If it's there but looks different, nobody knows.
        guard info["Destinations"] == nil || info["Destinations"] is [[String: Any]] else { return nil }
        let names = (info["Destinations"] as? [[String: Any]])?
            .map { $0["Name"] as? String ?? "a drive without a name" } ?? []
        let notes = "/Library/Preferences/com.apple.TimeMachine.plist"
        let data: Data
        do {
            data = try Data(contentsOf: URL(filePath: notes))
        } catch {
            // Only a refusal is about access. Anything else, such as no notes at all, isn't.
            let isRefused = (error as? CocoaError)?.code == .fileReadNoPermission
            return BackupState(destinations: names, history: isRefused ? .noAccess : .unclear)
        }
        let settings = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
        return BackupState(destinations: names, history: settings.map(history) ?? .unclear)
    }

    /// Only a list of dates is an answer, even an empty one. If it's missing or looks different, that
    /// says nothing about backups.
    static func history(_ settings: [String: Any]) -> BackupState.History {
        guard let list = settings["Destinations"] as? [[String: Any]], !list.isEmpty else { return .unclear }
        let dates = list.map { $0["SnapshotDates"] as? [Date] }
        let isComplete = dates.allSatisfy { $0 != nil }
        if let last = dates.compactMap(\.self).joined().max() { return .last(last, isComplete: isComplete) }
        return isComplete ? .noneYet : .unclear
    }

    /// Those of the startup drive. Nil if macOS couldn't say.
    public static func snapshots() async -> [LocalSnapshot]? {
        let output = await Command.run("/usr/sbin/diskutil", LocalSnapshots.listArguments, timeout: 40)
        guard output.isSuccess else { return nil }
        return LocalSnapshots.parse(output.data)?.map { LocalSnapshot(id: $0.id, date: $0.date) }
    }
}
