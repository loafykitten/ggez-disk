@testable import DiskKit
import Foundation

let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

struct Manifest: Decodable {
    struct Group: Decodable {
        var owner: String
        var copies: [String]
    }

    var files: Int
    var folders: Int
    var unreadable: Int
    var allocated: Int64
    var logical: Int64
    var topFolders: [String: Int64]
    var sharedGroups: [Group]

    /// Present only after `scripts/make-fixture.sh up`.
    static let current: Manifest? = {
        guard FileManager.default.fileExists(atPath: "/Volumes/GGEZTest"),
              let data = try? Data(contentsOf: repository.appending(path: ".build/fixtures/manifest.json"))
        else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }()
}

/// A throwaway folder that is deleted afterwards.
func withTemporaryFolder<T>(_ body: (URL) throws -> T) throws -> T {
    let folder = FileManager.default.temporaryDirectory.appending(path: "ggez-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    // The system's temporary folder is behind a link (/var), which the scanner refuses to follow.
    guard let resolved = realpath(folder.path, nil) else { throw CocoaError(.fileNoSuchFile) }
    defer { free(resolved) }
    return try body(URL(filePath: String(cString: resolved)))
}

func item(
    _ name: String, _ size: Int64 = 0, folder: Bool = false, id: UInt64 = 0, links: UInt32 = 1,
    clones: UInt32 = 0, cloneID: UInt64 = 0, privateSize: Int64? = nil, modified: UInt32 = 1000,
) -> (String, FileTree.NewItem) {
    (name, FileTree.NewItem(
        kind: folder ? .directory : .file, flags: folder ? [] : .hasPrivateSize,
        logicalSize: size, allocatedSize: size, privateSize: privateSize ?? size, fileID: id,
        modified: modified, linkCount: links, cloneCount: clones, cloneID: cloneID,
    ))
}

extension FileTree {
    @discardableResult
    mutating func appendChildren(_ items: [(String, NewItem)], to folder: NodeID) -> NodeID {
        var batch = Batch()
        for (name, item) in items {
            batch.add(item, name: Array(name.utf8))
        }
        return appendChildren(batch, to: folder)
    }

    func find(_ relative: String) -> NodeID {
        node(at: rootPath + "/" + relative)!
    }
}
