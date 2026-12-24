import Foundation

/// Scans a whole volume and explains the space that isn't in any file the scan could see.
public enum VolumeScan {
    public static let systemName = "macOS"
    public static let unaccountedName = "Not accounted for"

    public static func scanner(
        for volume: Volume, workers: Int? = nil, onOpen: (@Sendable (String) -> Void)? = nil
    ) throws(ScanError) -> DiskScanner {
        let names = volume.kind == .startup ? [systemName, unaccountedName] : [unaccountedName]
        return try DiskScanner(
            path: volume.scanPath, workers: workers ?? volume.suggestedWorkers,
            synthetic: names.map { .init(name: $0) }, onOpen: onOpen
        )
    }

    /// Fills in the space outside the scan. Compares the volume's own used space with what was
    /// scanned on that same volume; macOS has its own measured size.
    public static func account(for volume: Volume, in tree: inout FileTree) {
        let scanned = tree.scannedSize
        for node in tree.children(FileTree.root) where tree.kind(node) == .synthetic {
            let isSystem = tree.rawName(node) == systemName
            tree.setSyntheticSize(isSystem ? volume.systemSize : volume.used - scanned, of: node)
        }
        tree.refresh()
    }
}

public extension FileTree {
    /// Everything counted from real files, without macOS and unaccounted space.
    var scannedSize: Int64 {
        size(Self.root) - children(Self.root).filter { kind($0) == .synthetic }.reduce(0) { $0 + size($1) }
    }

    /// Used space that no scanned file explains, or nil when this wasn't a volume scan.
    var unaccountedNode: NodeID? {
        children(Self.root).first { kind($0) == .synthetic && rawName($0) == VolumeScan.unaccountedName }
    }
}
