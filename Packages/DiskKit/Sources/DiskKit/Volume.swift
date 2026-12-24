import CBulkScan
import Foundation
import IOKit

/// A mounted drive the user can scan.
public struct Volume: Identifiable, Hashable, Sendable {
    public enum Kind: Sendable {
        case startup, `internal`, external, network, diskImage
    }

    public enum Medium: Sendable {
        case solidState, rotational, unknown
    }

    public var name: String
    public var mountPath: String
    public var kind: Kind
    public var medium: Medium
    public var format: String
    public var isReadOnly: Bool
    public var capacity: Int64
    public var available: Int64
    /// Space used by this volume's own files.
    public var used: Int64
    /// Space on the same physical drive used by other volumes, such as macOS itself.
    public var usedByOthers: Int64
    /// Only for the startup drive: the measured size of the sealed system, Preboot and VM volumes.
    public var systemSize: Int64
    /// The drive's permanent ID, if its format has one.
    public var uuid: String?
    /// Changes every time the drive is connected.
    public var fileSystem: FileSystemID

    public var id: String {
        mountPath
    }

    /// Where the user's files on this drive live. The startup drive's are on a separate Data volume;
    /// scanning "/" instead would count everything twice.
    public var scanPath: String {
        kind == .startup ? PathMapper.dataVolume : mountPath
    }

    public var suggestedWorkers: Int {
        switch (kind, medium) {
        case (.network, _): 4
        case (_, .solidState): 6
        case (_, .rotational): 2
        case (_, .unknown): 4
        }
    }

    // MARK: Listing

    /// Can block on an unresponsive network drive, so don't call this on the main thread.
    public static func mounted() -> [Volume] {
        let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: Array(keys), options: [.skipHiddenVolumes]
        ) ?? []
        return urls.compactMap(Volume.init(url:)).sorted { a, b in
            a.sortRank != b.sortRank
                ? a.sortRank < b.sortRank : a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    private var sortRank: Int {
        switch kind {
        case .startup: 0
        case .internal: 1
        case .external: 2
        case .network: 3
        case .diskImage: 4
        }
    }

    private static let keys: Set<URLResourceKey> = [
        .volumeNameKey, .volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
        .volumeIsInternalKey, .volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeLocalizedFormatDescriptionKey,
        .volumeUUIDStringKey,
    ]

    public init?(url: URL) {
        guard let values = try? url.resourceValues(forKeys: Self.keys) else { return nil }
        let path = url.path(percentEncoded: false)
        mountPath = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        name = values.volumeLocalizedName ?? values.volumeName ?? url.lastPathComponent
        format = values.volumeLocalizedFormatDescription ?? ""
        isReadOnly = values.volumeIsReadOnly ?? false
        uuid = values.volumeUUIDString
        fileSystem = Self.fileSystem(at: mountPath == "/" ? PathMapper.dataVolume : mountPath) ?? .init()

        let device = DeviceInfo(mountPath: mountPath)
        medium = device.medium
        kind = if mountPath == "/" {
            .startup
        } else if values.volumeIsLocal == false {
            .network
        } else if device.isDiskImage {
            .diskImage
        } else {
            values.volumeIsInternal == true ? .internal : .external
        }

        capacity = Int64(values.volumeTotalCapacity ?? 0)
        available = Int64(values.volumeAvailableCapacity ?? 0)
        let space = Self.space(at: kind == .startup ? PathMapper.dataVolume : mountPath)
        if let space, space.size > 0 {
            capacity = space.size
            available = space.available
        }
        guard capacity > 0 else { return nil }
        used = space.flatMap { $0.has_used ? $0.used : nil } ?? max(0, capacity - available)
        usedByOthers = max(0, capacity - available - used)
        systemSize = 0
        if kind == .startup {
            let paths = ["/"] + ["Preboot", "VM", "Update"].map { "/System/Volumes/" + $0 }
            let measured = paths.compactMap { Self.space(at: $0) }.filter(\.has_used).reduce(0) { $0 + $1.used }
            systemSize = min(measured, usedByOthers)
        }
    }

    static func space(at path: String) -> ggez_volume_space? {
        var space = ggez_volume_space()
        return ggez_volume_usage(path, &space) == 0 ? space : nil
    }

    /// Which drive a folder is on.
    public static func fileSystem(at path: String) -> FileSystemID? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        return FileSystemID(first: info.f_fsid.val.0, second: info.f_fsid.val.1)
    }

    /// Names the pool of free space a folder draws from. APFS volumes on one drive share theirs.
    public static func spacePool(at path: String) -> String? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        func text(_ bytes: UnsafeRawBufferPointer) -> String {
            String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        }
        let device = withUnsafeBytes(of: info.f_mntfromname, text)
        guard withUnsafeBytes(of: info.f_fstypename, text) == "apfs" else { return device }
        // "/dev/disk3s1" and "/dev/disk3s3s1" are both on "/dev/disk3".
        return device.firstMatch(of: /^\/dev\/disk[0-9]+/).map { String($0.output) } ?? device
    }

    /// Space used by a drive's own files, as macOS measures it.
    public static func usedSpace(at path: String) -> Int64? {
        space(at: path).map { $0.has_used ? $0.used : max(0, $0.size - $0.available) }
    }

    /// Names the drive that holds a path in a way that no other drive shares, now or later. Nil if
    /// it has nothing of the kind.
    public static func permanentID(at path: String) -> String? {
        let path = path == "/" ? PathMapper.dataVolume : path
        let values = try? URL(filePath: path).resourceValues(forKeys: [.volumeUUIDStringKey, .volumeIsLocalKey])
        if let uuid = values?.volumeUUIDString { return uuid }
        var info = statfs()
        guard values?.volumeIsLocal == false, statfs(path, &info) == 0 else { return nil }
        // A network share is known by its server and name.
        return withUnsafeBytes(of: info.f_mntfromname) { raw in
            "share:" + String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    /// Free space right now, for measuring what an operation really gave back.
    public static func availableSpace(at path: String) -> Int64? {
        space(at: path)?.available
    }

    /// Whether `path` sits on a solid-state drive, a rotating disk, or something unknown.
    public static func medium(at path: String) -> Medium {
        DeviceInfo(mountPath: path).medium
    }
}

private struct DeviceInfo {
    var medium = Volume.Medium.unknown
    var isDiskImage = false

    init(mountPath: String) {
        var info = statfs()
        guard statfs(mountPath, &info) == 0 else { return }
        let device = withUnsafeBytes(of: info.f_mntfromname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        guard device.hasPrefix("/dev/"),
              let matching = IOBSDNameMatching(kIOMainPortDefault, 0, String(device.dropFirst(5)))
        else { return }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        func search(_ key: String) -> [String: Any]? {
            IORegistryEntrySearchCFProperty(
                service, kIOServicePlane, key as CFString, kCFAllocatorDefault,
                IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
            ) as? [String: Any]
        }
        switch search("Device Characteristics")?["Medium Type"] as? String {
        case "Solid State": medium = .solidState
        case "Rotational": medium = .rotational
        default: break
        }
        isDiskImage = search("Protocol Characteristics")?["Physical Interconnect"] as? String == "Virtual Interface"
    }
}
