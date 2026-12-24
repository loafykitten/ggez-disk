import AppKit
import DiskKit
import SwiftUI
import UniformTypeIdentifiers

/// Finder-like icons. By type where possible, and loaded off the main thread for apps, so drawing a
/// list never touches the drive on the main thread.
@MainActor
enum ItemIcon {
    private struct Box: @unchecked Sendable {
        var image: NSImage
    }

    private static var byType: [String: NSImage] = [:]
    private nonisolated(unsafe) static let appIcons: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 256
        return cache
    }()

    static func clearAppIcons() {
        appIcons.removeAllObjects()
    }

    /// Returns the icon immediately if it's by type or already cached; otherwise returns the
    /// placeholder and the `(key, path)` needed to load the real app icon in the background.
    static func resolve(for node: NodeID, in tree: FileTree) -> (image: NSImage, load: (key: String, path: String)?) {
        let name = tree.rawName(node)
        let suffix = fileExtension(of: name)
        switch tree.kind(node) {
        case .directory where suffix.isEmpty: return (cached("folder") { .folder }, nil)
        case .directory:
            if suffix == "app" {
                let path = tree.path(node)
                let modified = tree.lastModified(node)?.timeIntervalSince1970 ?? 0
                let key = "\(tree.fileSystem.first):\(tree.fileSystem.second):\(tree.fileID(node)):\(modified):\(path)"
                if let hit = appIcons.object(forKey: key as NSString) { return (hit, nil) }
                return (cached("app") { .applicationBundle }, (key, path))
            }
            return (cached("d." + suffix) { UTType(filenameExtension: suffix, conformingTo: .package) ?? .folder }, nil)
        case .symlink: return (cached("link") { .symbolicLink }, nil)
        case .synthetic: return (cached("volume") { .internalDrive }, nil)
        default: return (cached("f." + suffix) { UTType(filenameExtension: suffix) ?? .data }, nil)
        }
    }

    static func loadAppIcon(key: String, path: String) async -> NSImage {
        if let hit = appIcons.object(forKey: key as NSString) { return hit }
        let box = await inBackground(priority: .utility) { _ -> Box in
            if let hit = appIcons.object(forKey: key as NSString) { return Box(image: hit) }
            let icon = NSWorkspace.shared.icon(forFile: path)
            appIcons.setObject(icon, forKey: key as NSString)
            return Box(image: icon)
        }
        return box.image
    }

    /// For things that aren't there any more.
    static func generic(named name: String, isFolder: Bool) -> NSImage {
        let suffix = fileExtension(of: name)
        if isFolder { return cached("folder") { .folder } }
        return cached("f." + suffix) { UTType(filenameExtension: suffix) ?? .data }
    }

    private static func cached(_ key: String, _ type: () -> UTType) -> NSImage {
        if let image = byType[key] { return image }
        let image = NSWorkspace.shared.icon(for: type())
        byType[key] = image
        return image
    }

    private static func fileExtension(of name: String) -> String {
        let utf8 = name.utf8
        guard let dot = utf8.lastIndex(of: UInt8(ascii: ".")), dot > utf8.startIndex else { return "" }
        return String(decoding: utf8[utf8.index(after: dot)...], as: UTF8.self).lowercased()
    }
}

struct ItemIconView: View {
    let node: NodeID?
    let tree: FileTree
    var fallbackName = ""
    var fallbackIsFolder = false
    var size: CGFloat = 22
    @State private var loaded: (key: String, image: NSImage)?

    var body: some View {
        let resolved: (image: NSImage, load: (key: String, path: String)?) = if let node {
            ItemIcon.resolve(for: node, in: tree)
        } else {
            (ItemIcon.generic(named: fallbackName, isFolder: fallbackIsFolder), nil)
        }
        let image = if let load = resolved.load, loaded?.key == load.key {
            loaded?.image ?? resolved.image
        } else {
            resolved.image
        }
        Image(nsImage: image).resizable().frame(width: size, height: size)
            .task(id: resolved.load?.key) {
                guard let load = resolved.load else { return }
                let icon = await ItemIcon.loadAppIcon(key: load.key, path: load.path)
                if !Task.isCancelled { loaded = (load.key, icon) }
            }
    }
}

extension UTType {
    static let internalDrive = UTType("com.apple.storage-internal") ?? .volume
}
