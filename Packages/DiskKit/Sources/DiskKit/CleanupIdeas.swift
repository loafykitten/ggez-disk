// swiftlint:disable line_length
import Foundation

/// Something that often takes up space, explained so the user can decide.
public struct CleanupIdea: Identifiable, Sendable, Equatable {
    public enum Safety: Int, Sendable, CaseIterable {
        /// Apps recreate it when they need it.
        case rebuildsItself
        /// It can be downloaded or built again with some effort.
        case replaceable
        /// It may be the only copy.
        case lookFirst
        /// Shown so the user knows, with nothing to add to the Basket.
        case information
    }

    public var id: String
    public var title: String
    public var explanation: String
    public var symbol: String
    public var safety: Safety
    /// Biggest first.
    public var nodes: [NodeID]
    public var size: Int64
}

private struct IdeaRule {
    var id: String
    var title: String
    var explanation: String
    var symbol: String
    var safety: CleanupIdea.Safety
    /// Smaller finds aren't worth the user's attention.
    var minimum: Int64 = 1_000_000
    var match: Match

    enum Match {
        /// Everything directly inside these folders of a home folder, except names with a prefix.
        case insideHome([String], except: [String] = [])
        /// These folders of a home folder themselves.
        case homeItems([String])
        /// Folders with this name next to a file with that name.
        case folder(String, beside: String)
        /// Files with these extensions directly inside a folder with this name.
        case files([String], inFolder: String)
        /// Files or packages with these extensions or names, at least this big.
        case named([String], extensions: [String], atLeast: Int64)
        /// Big files that haven't changed in a year.
        case oldFiles(atLeast: Int64)
        case trash
    }
}

public extension CleanupIdea {
    private static let rules: [IdeaRule] = [
        IdeaRule(
            id: "derived-data", title: "Xcode build files",
            explanation: "Left over from building apps. Xcode makes them again the next time you build, which will be slower once.",
            symbol: "hammer", safety: .rebuildsItself, match: .insideHome(["Library/Developer/Xcode/DerivedData"])
        ),
        IdeaRule(
            id: "package-caches", title: "Developer tool downloads",
            explanation: "Packages that Homebrew, npm, pip, Cargo and Gradle keep in case they're needed again. They're downloaded again if so.",
            symbol: "shippingbox", safety: .rebuildsItself, match: .homeItems([
                "Library/Caches/Homebrew", "Library/Caches/pip", "Library/Caches/Yarn", "Library/Caches/CocoaPods",
                "Library/Caches/org.swift.swiftpm", "Library/Caches/pnpm", ".npm/_cacache", ".cargo/registry",
                ".gradle/caches", ".cache/uv", ".cache/pip", ".bun/install/cache",
            ])
        ),
        IdeaRule(
            id: "app-caches", title: "App caches",
            explanation: "Temporary copies that apps keep to be faster. Apps make them again. Quit the app first.",
            symbol: "bolt", safety: .rebuildsItself, minimum: 5_000_000, match: .insideHome(
                ["Library/Caches"],
                except: ["com.apple.", "CloudKit", "Homebrew", "pip", "Yarn", "CocoaPods", "org.swift.swiftpm", "pnpm"]
            )
        ),
        IdeaRule(
            id: "node-modules", title: "JavaScript packages",
            explanation: "The node_modules folder in each project. Running the project's install command brings it back.",
            symbol: "curlybraces", safety: .replaceable, match: .folder("node_modules", beside: "package.json")
        ),
        IdeaRule(
            id: "rust-target", title: "Rust build files",
            explanation: "The target folder in each Rust project. Building the project makes it again.",
            symbol: "gearshape.2", safety: .replaceable, match: .folder("target", beside: "Cargo.toml")
        ),
        IdeaRule(
            id: "device-support", title: "Support files for old iPhones and iPads",
            explanation: "Xcode copies these from every device you connect. It makes them again when a device is next connected.",
            symbol: "iphone", safety: .replaceable, match: .insideHome([
                "Library/Developer/Xcode/iOS DeviceSupport", "Library/Developer/Xcode/watchOS DeviceSupport",
                "Library/Developer/Xcode/tvOS DeviceSupport",
            ])
        ),
        IdeaRule(
            id: "installers", title: "Installers in Downloads",
            explanation: "Once an app is installed, its installer isn't needed. You can usually download it again.",
            symbol: "arrow.down.app", safety: .replaceable, match: .files(["pkg", "xip"], inFolder: "Downloads")
        ),
        IdeaRule(
            id: "disk-images", title: "Disk images in Downloads",
            explanation: "Usually app installers, which you can download again. Check for any you made yourself.",
            symbol: "opticaldisc", safety: .lookFirst, match: .files(["dmg", "iso"], inFolder: "Downloads")
        ),
        IdeaRule(
            id: "device-backups", title: "iPhone and iPad backups",
            explanation: "Backups made by Finder. If a device is lost, this may be the only copy of what was on it.",
            symbol: "externaldrive.badge.timemachine", safety: .lookFirst,
            match: .insideHome(["Library/Application Support/MobileSync/Backup"])
        ),
        IdeaRule(
            id: "xcode-archives", title: "Archived app builds",
            explanation: "Builds you submitted or shared. They're needed to read crash reports from those versions.",
            symbol: "archivebox", safety: .lookFirst, match: .insideHome(["Library/Developer/Xcode/Archives"])
        ),
        IdeaRule(
            id: "virtual-machines", title: "Virtual machines and Docker",
            explanation: "Each one is a whole computer in a file, including everything saved inside it.",
            symbol: "pc", safety: .lookFirst, match: .named(
                ["Docker.raw"], extensions: ["vmdk", "qcow2", "vdi", "vhdx", "utm", "vmwarevm", "pvm"],
                atLeast: 500_000_000
            )
        ),
        IdeaRule(
            id: "old-files", title: "Big files you haven't changed in a year",
            explanation: "Only you know whether these matter. Moving them to another drive is a good option.",
            symbol: "clock", safety: .lookFirst, match: .oldFiles(atLeast: 100_000_000)
        ),
        IdeaRule(
            id: "simulators", title: "Xcode simulators",
            explanation: "Remove these in Xcode (Settings › Components) or with “xcrun simctl delete unavailable”. Deleting the files by hand confuses Xcode.",
            symbol: "ipad.and.iphone", safety: .information,
            match: .homeItems(["Library/Developer/CoreSimulator"])
        ),
        IdeaRule(
            id: "trash", title: "The Trash",
            explanation: "Items here still use space until you empty the Trash in Finder.",
            symbol: "trash", safety: .information, match: .trash
        ),
    ]

    /// Finds the ideas that apply. `isAllowed` filters out anything the user couldn't remove.
    static func find(
        in tree: FileTree, now: Date = .now, mapper: PathMapper = .system, isAllowed: (NodeID) -> Bool = { _ in true }
    ) -> [CleanupIdea] {
        let finder = IdeaFinder(tree: tree, now: now, mapper: mapper)
        // What the information cards cover is handled somewhere else, so no other idea may offer it.
        var claimed = Set(rules.filter { $0.safety == .information }.flatMap { finder.nodes(for: $0.match) })
        return rules.compactMap { rule in
            var nodes = finder.nodes(for: rule.match).filter { tree.size($0) > 0 }
            if rule.safety != .information {
                nodes = nodes.filter { node in
                    // The first idea that covers something is the most specific one.
                    !claimed.contains(node) && !tree.ancestors(node)
                        .contains(where: claimed.contains) && isAllowed(node)
                }
                claimed.formUnion(nodes)
            }
            nodes = tree.sortedBySize(tree.withoutNested(nodes))
            let size = nodes.reduce(0) { $0 + tree.size($1) }
            guard size >= rule.minimum else { return nil }
            return CleanupIdea(
                id: rule.id, title: rule.title, explanation: rule.explanation, symbol: rule.symbol,
                safety: rule.safety, nodes: nodes, size: size
            )
        }
    }
}

private struct IdeaFinder {
    let tree: FileTree
    let now: Date
    let mapper: PathMapper

    /// Home folders covered by this scan, with the part of the path below them that is scanned.
    private var homes: [String] {
        let root = mapper.finderPath(tree.rootPath)
        let parts = root.split(separator: "/")
        if root == "/" {
            guard let users = tree.node(at: child(of: tree.rootPath, "Users")) else { return [] }
            return tree.children(users).filter(tree.isDirectory).map(tree.path)
        }
        if parts.first == "Users", parts.count == 1 {
            return tree.children(FileTree.root).filter(tree.isDirectory).map(tree.path)
        }
        if parts.first == "Users", parts.count >= 2 { return ["/Users/" + parts[1]] }
        return []
    }

    private func child(of path: String, _ name: String) -> String {
        path == "/" ? "/" + name : path + "/" + name
    }

    func nodes(for match: IdeaRule.Match) -> [NodeID] {
        switch match {
        case let .insideHome(folders, except):
            return homes.flatMap { home in
                folders.compactMap { tree.node(at: home + "/" + $0) }.flatMap(tree.children).filter { node in
                    let name = tree.rawName(node)
                    return !except.contains(where: name.hasPrefix)
                }
            }
        case let .homeItems(items):
            return homes.flatMap { home in items.compactMap { tree.node(at: home + "/" + $0) } }
        case let .folder(name, companion):
            // Scanning a folder inside an app or library shows nothing that marks it as one.
            if isRootManaged { return [] }
            let managed = managedFolders()
            return matching(isExcluded: { managed.contains($0) || tree.isPackage($0) }) { node in
                tree.isDirectory(node) && hasName(node, name) && tree.parent(node).map { parent in
                    tree.children(parent).contains { !tree.isDirectory($0) && hasName($0, companion) }
                } == true
            }
        case let .files(extensions, folder):
            return matching { node in
                !tree.isDirectory(node) && tree.parent(node).map { hasName($0, folder) } == true
                    && extensions.contains(tree.fileExtension(node))
            }
        case let .named(names, extensions, minimum):
            return matching { node in
                tree.size(node) >= minimum
                    && (names.contains(tree.rawName(node)) || extensions.contains(tree.fileExtension(node)))
            }
        case let .oldFiles(minimum):
            if isRootManaged { return [] }
            var query = LargestQuery()
            query.subject = .files
            query.minimumSize = minimum
            query.unmodifiedSince = Calendar.current.date(byAdding: .year, value: -1, to: now)
            return tree.largest(query) { node in
                // Apps and libraries are old because they're finished, not because they're forgotten.
                let path = mapper.finderPath(tree.path(node))
                return !tree.isPackage(node) && !path.contains("/Library/") && !path.hasPrefix("/Applications/")
                    && !path.hasPrefix("/private/") && !path.hasPrefix("/usr/") && !path.hasPrefix("/opt/")
            }
        case .trash:
            return matching { node in
                tree.isDirectory(node) && (hasName(node, ".Trash") || hasName(node, ".Trashes"))
            }
        }
    }

    /// Apps and libraries contain project-like folders that they need to work.
    private func managedFolders() -> Set<NodeID> {
        Set(Self.managedPlaces.compactMap { tree.node(atFinderPath: $0, mapper: mapper) }
            + homes.compactMap { tree.node(at: $0 + "/Library") })
    }

    private static let managedPlaces = ["/Applications", "/Library", "/System", "/opt", "/usr", "/private"]

    private var isRootManaged: Bool {
        let root = mapper.finderPath(tree.rootPath)
        let parts = root.split(separator: "/")
        return Self.managedPlaces.contains { root == $0 || root.hasPrefix($0 + "/") }
            || (parts.count > 2 && parts[0] == "Users" && parts[2] == "Library")
            || FileTree.isInsidePackage(root)
    }

    private func hasName(_ node: NodeID, _ name: String) -> Bool {
        Int(tree.nameLengths[Int(node)]) == name.utf8.count && tree.nameBytes(node).elementsEqual(name.utf8)
    }

    /// Checks every item, but doesn't look inside something that already matched.
    private func matching(
        isExcluded: (NodeID) -> Bool = { _ in false }, _ test: (NodeID) -> Bool
    ) -> [NodeID] {
        var result: [NodeID] = []
        var isInside = [Bool](repeating: false, count: tree.count)
        for index in 1 ..< max(1, tree.count) {
            let node = NodeID(index)
            if tree.isRemoved(node) || tree.kind(node) == .synthetic { continue }
            if isInside[Int(tree.parents[index])] {
                isInside[index] = true
            } else if isExcluded(node) {
                isInside[index] = true
            } else if test(node) {
                isInside[index] = true
                result.append(node)
            }
        }
        return result
    }
}

// swiftlint:enable line_length
