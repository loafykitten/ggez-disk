@testable import DiskKit
import Foundation
import Testing

/// Builds a tree from paths. Folders are created as needed.
private func tree(at root: String = "/r", _ files: [(String, Int64)], modified: UInt32 = 4_000_000_000) -> FileTree {
    final class Folder {
        var folders: [String: Folder] = [:]
        var files: [(String, Int64)] = []
    }
    let top = Folder()
    for (path, size) in files {
        var folder = top
        let parts = path.split(separator: "/").map(String.init)
        for part in parts.dropLast() {
            let next = folder.folders[part] ?? Folder()
            folder.folders[part] = next
            folder = next
        }
        folder.files.append((parts.last!, size))
    }
    var result = FileTree(rootPath: root)
    var queue: [(Folder, NodeID)] = [(top, 0)]
    while let (folder, node) = queue.popLast() {
        let names = folder.folders.keys.sorted()
        let first = result.appendChildren(
            names.map { item($0, folder: true) } + folder.files.map { item($0.0, $0.1, modified: modified) }, to: node
        )
        for (offset, name) in names.enumerated() {
            queue.append((folder.folders[name]!, first + NodeID(offset)))
        }
    }
    result.refresh()
    return result
}

struct LargestTests {
    private func folders(_ tree: FileTree, all: Bool = false) -> [String] {
        var query = LargestQuery()
        query.includesWrappers = all
        return tree.largest(query).map { String(tree.path($0).dropFirst(3)) }
    }

    @Test func wrappersGiveWayToTheFolderThatMatters() {
        let tree = tree([
            ("Users/me/Movies/Trip/a.mov", 500), ("Users/me/Movies/Trip/b.mov", 400), ("Users/me/Movies/c.mov", 50),
            ("Users/me/note.txt", 1),
        ])
        #expect(folders(tree) == ["Users/me/Movies/Trip"])
        #expect(folders(tree, all: true) == ["Users", "Users/me", "Users/me/Movies", "Users/me/Movies/Trip"])
    }

    @Test func aBigFolderInsideABigFolderShowsBoth() {
        let tree = tree([("Work/A/a.bin", 600), ("Work/B/b.bin", 400)])
        #expect(folders(tree) == ["Work", "Work/A", "Work/B"])
    }

    @Test func packagesAndToolFoldersAreOneItem() {
        let tree = tree([
            ("Apps/X.app/Contents/Resources/big.car", 500), ("Apps/X.app/Contents/MacOS/X", 300),
            ("web/node_modules/a/i.js", 400), ("web/node_modules/b/i.js", 350), ("web/index.js", 200),
        ])
        #expect(folders(tree) == ["web", "Apps/X.app", "web/node_modules"])
    }

    @Test func leavesOutWhatIsNotAllowedButNotItsContents() {
        let tree = tree([("Library/A/a", 500), ("Library/B/b", 400)])
        let result = tree.largest(LargestQuery()) { tree.name($0) != "Library" }
        #expect(result.map(tree.name) == ["A", "B"])
    }

    @Test func looksPastItemsThatAreNotAllowed() {
        let blocked = (0 ..< 6000).map { ("blocked/f\($0)", Int64(1000 + $0)) }
        let tree = tree(blocked + [("ok/small", 5)])
        var query = LargestQuery()
        query.subject = .files
        #expect(tree.largest(query) { tree.name($0) == "small" }.map(tree.name) == ["small"])
    }

    @Test func showAllIncludesToolFolderContents() {
        let tree = tree([("web/node_modules/big/x", 500), ("web/node_modules/small/x", 10)])
        #expect(folders(tree) == ["web/node_modules"])
        #expect(folders(tree, all: true).contains("web/node_modules/big"))
    }

    @Test func partlyReadFoldersAreNotCalledOld() {
        var tree = FileTree(rootPath: "/r")
        let project = tree.appendChildren([item("project", folder: true)], to: 0)
        let first = tree.appendChildren([item("old", 10, modified: 100), item("secret", folder: true)], to: project)
        tree.setFlag(.unreadable, on: first + 1)
        tree.refresh()
        var query = LargestQuery()
        query.unmodifiedSince = Date(timeIntervalSince1970: 5000)
        #expect(tree.largest(query).isEmpty)
    }

    @Test func equalFoldersComeInNameOrder() {
        let tree = tree([("c/x", 100), ("a/x", 100), ("b/x", 100)])
        #expect(folders(tree) == ["a", "b", "c"])
    }

    @Test func filesWithFilters() {
        let tree = tree([
            ("a/film.MOV", 900), ("a/song.mp3", 300), ("a/X.app/Contents/x", 700), ("b/plain", 500), ("b/empty.mov", 0),
        ])
        var query = LargestQuery()
        query.subject = .files
        #expect(tree.largest(query).map(tree.name) == ["film.MOV", "X.app", "plain", "song.mp3"])
        query.category = .video
        #expect(tree.largest(query).map(tree.name) == ["film.MOV"])
        query.category = nil
        query.minimumSize = 600
        #expect(tree.largest(query).map(tree.name) == ["film.MOV", "X.app"])
        query.limit = 1
        #expect(tree.largest(query).count == 1)
    }

    @Test func oldFoldersNeedEverythingInsideToBeOld() {
        var tree = FileTree(rootPath: "/r")
        let first = tree.appendChildren([item("old", folder: true), item("mixed", folder: true)], to: 0)
        tree.appendChildren([item("x", 10, modified: 100)], to: first)
        tree.appendChildren([item("y", 10, modified: 100), item("z", 10, modified: 9000)], to: first + 1)
        tree.refresh()
        var query = LargestQuery()
        query.unmodifiedSince = Date(timeIntervalSince1970: 5000)
        #expect(tree.largest(query).map(tree.name) == ["old"])
    }
}

struct SearchTests {
    private let sample = tree([
        ("Photos/Café Trip.JPG", 50), ("Photos/cafe\u{301}.png", 40), ("docs/CAFETERIA.txt", 90), ("docs/a:b.txt", 5),
        ("other/tea.txt", 10),
    ])

    @Test(arguments: [
        ("cafe", 3),
        ("CAFÉ", 3),
        ("trip.jpg", 1),
        ("photos", 1),
        ("a/b", 1),
        ("zzz", 0),
        ("  ", 0),
        ("", 0),
    ])
    func finds(text: String, count: Int) {
        #expect(sample.search(text).matchCount == count)
    }

    @Test func biggestFirstAndLimited() {
        let result = sample.search("cafe", limit: 2)
        #expect(result.nodes.map(sample.name) == ["CAFETERIA.txt", "Café Trip.JPG"])
        #expect(result.matchCount == 3)
    }

    @Test func removedItemsAreNotFound() {
        var tree = sample
        tree.remove([tree.find("docs")], released: false)
        #expect(tree.search("cafeteria").matchCount == 0)
    }
}

struct CleanupTests {
    private let mega: Int64 = 1_000_000

    private func ideas(_ tree: FileTree) -> [String: [String]] {
        let found = CleanupIdea.find(in: tree, mapper: PathMapper(table: "/Users\tUsers"))
        return Dictionary(uniqueKeysWithValues: found.map { idea in
            (idea.id, idea.nodes.map { String(tree.path($0).dropFirst(tree.rootPath.count)) }.sorted())
        })
    }

    @Test func homeRulesMatchTheRightPlaces() {
        let base = "Users/me/Library/"
        let tree = tree(at: "/System/Volumes/Data", [
            (base + "Developer/Xcode/DerivedData/App-abc/x", 50 * mega), (base + "Caches/com.example/x", 20 * mega),
            (base + "Caches/com.apple.Safari/x", 20 * mega), (base + "Caches/Homebrew/x", 30 * mega),
            (base + "Application Support/MobileSync/Backup/0001/x", 40 * mega),
            (base + "Developer/Xcode/Archives/2025/x", 5 * mega),
            (base + "Developer/Xcode/iOS DeviceSupport/18.0/x", 5 * mega),
            (base + "Developer/CoreSimulator/Devices/x", 5 * mega), ("Users/me/.Trash/old", 5 * mega),
            // Look-alikes elsewhere.
            ("Users/me/Projects/DerivedData/x", 50 * mega), ("Backup/x", 50 * mega),
        ])
        let found = ideas(tree)
        #expect(found["derived-data"] == ["/Users/me/Library/Developer/Xcode/DerivedData/App-abc"])
        #expect(found["app-caches"] == ["/Users/me/Library/Caches/com.example"])
        #expect(found["package-caches"] == ["/Users/me/Library/Caches/Homebrew"])
        #expect(found["device-backups"] == ["/Users/me/Library/Application Support/MobileSync/Backup/0001"])
        #expect(found["xcode-archives"] == ["/Users/me/Library/Developer/Xcode/Archives/2025"])
        #expect(found["device-support"] == ["/Users/me/Library/Developer/Xcode/iOS DeviceSupport/18.0"])
        #expect(found["simulators"] == ["/Users/me/Library/Developer/CoreSimulator"])
        #expect(found["trash"] == ["/Users/me/.Trash"])
    }

    @Test func projectFoldersNeedTheirProjectFile() {
        let tree = tree([
            ("web/package.json", 1), ("web/node_modules/a/node_modules/b/x", 9 * mega), (
                "web/node_modules/a/package.json",
                1
            ),
            ("lib/node_modules/x", 9 * mega), ("rust/Cargo.toml", 1), ("rust/target/debug/x", 9 * mega),
            ("photos/target/x", 9 * mega),
        ])
        let found = ideas(tree)
        #expect(found["node-modules"] == ["/web/node_modules"]) // Once, not again for the nested one.
        #expect(found["rust-target"] == ["/rust/target"])
    }

    @Test func installersOnlyInDownloads() {
        let tree = tree([
            ("Downloads/App.dmg", 9 * mega), ("Downloads/Setup.pkg", 9 * mega), ("Downloads/photo.jpg", 9 * mega), (
                "Backups/System.dmg",
                9 * mega
            ),
            ("Downloads/sub/Other.pkg", 9 * mega),
        ])
        #expect(ideas(tree)["disk-images"] == ["/Downloads/App.dmg"])
        #expect(ideas(tree)["installers"] == ["/Downloads/Setup.pkg"])
    }

    @Test func originalsInsideAPhotoLibraryAreNotCalledOld() {
        let old = tree(
            at: "/Users/me/Pictures/Photos Library.photoslibrary/originals", [("0/video.mov", 900 * mega)],
            modified: 1000
        )
        #expect(ideas(old).isEmpty)
    }

    @Test func oldAndVirtualFiles() {
        let old = tree([
            ("Movies/old.mov", 200 * mega), ("Movies/small.mov", mega), ("VM/Windows.vmwarevm/disk", 900 * mega),
        ], modified: 1000)
        let found = ideas(old)
        #expect(found["old-files"] == ["/Movies/old.mov"])
        #expect(found["virtual-machines"] == ["/VM/Windows.vmwarevm"])
        #expect(ideas(tree([("Movies/new.mov", 200 * mega)]))["old-files"] == nil)
    }

    @Test func leavesAppsAndLibrariesAlone() {
        let tree = tree(at: "/System/Volumes/Data", [
            ("Applications/Chat.app/Contents/Resources/app/package.json", 1),
            ("Applications/Chat.app/Contents/Resources/app/node_modules/x", 50 * mega),
            ("Users/me/Tools/Other.app/Contents/Resources/package.json", 1),
            ("Users/me/Tools/Other.app/Contents/Resources/node_modules/x", 50 * mega),
            ("Users/me/Library/Application Support/Editor/ext/package.json", 1),
            ("Users/me/Library/Application Support/Editor/ext/node_modules/x", 50 * mega),
            ("Users/me/Code/web/package.json", 1), ("Users/me/Code/web/node_modules/x", 50 * mega),
        ])
        #expect(ideas(tree)["node-modules"] == ["/Users/me/Code/web/node_modules"])
    }

    @Test(arguments: [
        "/Applications/Chat.app/Contents/Resources", "/Users/me/Library/Application Support/Editor",
        "/Users/me/X.app/Contents",
    ])
    func scanningInsideAnAppOffersNothingFromIt(root: String) {
        let tree = tree(at: root, [("package.json", 1), ("node_modules/x", 50 * mega)])
        #expect(ideas(tree)["node-modules"] == nil)
    }

    @Test func simulatorsAreNeverOfferedElsewhere() {
        let tree = tree(at: "/System/Volumes/Data", [
            ("Users/me/Library/Developer/CoreSimulator/Devices/A/data/web/package.json", 1),
            ("Users/me/Library/Developer/CoreSimulator/Devices/A/data/web/node_modules/x", 50 * mega),
            ("Users/me/Library/Developer/CoreSimulator/Devices/A/data/vm.qcow2", 900 * mega),
        ], modified: 1000)
        #expect(Set(ideas(tree).keys) == ["simulators"])
    }

    @Test func nothingFoundInAnEmptyTree() {
        #expect(CleanupIdea.find(in: tree([])).isEmpty)
    }
}
