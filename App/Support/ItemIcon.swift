import AppKit
import DiskKit
import UniformTypeIdentifiers

/// Finder-like icons. By type where possible, so drawing a list doesn't touch the files.
@MainActor
enum ItemIcon {
    private static var byType: [String: NSImage] = [:]

    static func image(for node: NodeID, in tree: FileTree) -> NSImage {
        let name = tree.rawName(node)
        let suffix = (name as NSString).pathExtension.lowercased()
        switch tree.kind(node) {
        case .directory where suffix.isEmpty: return cached("folder") { .folder }
        case .directory:
            // Apps and other packages have their own icon.
            if suffix == "app" { return NSWorkspace.shared.icon(forFile: tree.path(node)) }
            return cached("d." + suffix) { UTType(filenameExtension: suffix, conformingTo: .package) ?? .folder }
        case .symlink: return cached("link") { .symbolicLink }
        case .synthetic: return cached("volume") { .internalDrive }
        default: return cached("f." + suffix) { UTType(filenameExtension: suffix) ?? .data }
        }
    }

    /// For things that aren't there any more.
    static func generic(named name: String, isFolder: Bool) -> NSImage {
        let suffix = (name as NSString).pathExtension.lowercased()
        if isFolder { return cached("folder") { .folder } }
        return cached("f." + suffix) { UTType(filenameExtension: suffix) ?? .data }
    }

    private static func cached(_ key: String, _ type: () -> UTType) -> NSImage {
        if let image = byType[key] { return image }
        let image = NSWorkspace.shared.icon(for: type())
        byType[key] = image
        return image
    }
}

extension UTType {
    static let internalDrive = UTType("com.apple.storage-internal") ?? .volume
}
