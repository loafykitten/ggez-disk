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
        var infoMatches: [String: [NodeID]] = [:]
        var claimed = Set<NodeID>()
        for rule in rules where rule.safety == .information {
            let found = finder.nodes(for: rule)
            infoMatches[rule.id] = found
            claimed.formUnion(found)
        }
        return rules.compactMap { rule in
            var nodes = (infoMatches[rule.id] ?? finder.nodes(for: rule)).filter { tree.size($0) > 0 }
            if rule.safety != .information {
                nodes = nodes.filter { node in
                    // The first idea that covers something is the most specific one.
                    !claimed.contains(node) && !tree.hasAncestor(of: node, in: claimed) && isAllowed(node)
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
    let homes: [String]
    let isRootManaged: Bool
    let scanned: [String: [NodeID]]

    private static let managedPlaces = ["/Applications", "/Library", "/System", "/opt", "/usr", "/private"]
    private static let installerExtFallback: Set<String> = ["pkg", "xip"]
    private static let installerExtKeys: Set<SmallASCIIKey> = Set(
        installerExtFallback.compactMap(SmallASCIIKey.init(lowercasedASCII:))
    )
    private static let diskImageExtFallback: Set<String> = ["dmg", "iso"]
    private static let diskImageExtKeys: Set<SmallASCIIKey> = Set(
        diskImageExtFallback.compactMap(SmallASCIIKey.init(lowercasedASCII:))
    )
    private static let vmExtFallback: Set<String> = ["vmdk", "qcow2", "vdi", "vhdx", "utm", "vmwarevm", "pvm"]
    private static let vmExtKeys: Set<SmallASCIIKey> = Set(
        vmExtFallback.compactMap(SmallASCIIKey.init(lowercasedASCII:))
    )

    private static let nodeModulesBytes = Array("node_modules".utf8)
    private static let packageJsonBytes = Array("package.json".utf8)
    private static let targetBytes = Array("target".utf8)
    private static let cargoTomlBytes = Array("Cargo.toml".utf8)
    private static let downloadsBytes = Array("Downloads".utf8)
    private static let dockerRawBytes = Array("Docker.raw".utf8)

    init(tree: FileTree, now: Date, mapper: PathMapper) {
        self.tree = tree
        self.now = now
        self.mapper = mapper
        let root = mapper.finderPath(tree.rootPath)
        let parts = root.split(separator: "/")
        isRootManaged = Self.managedPlaces.contains { root == $0 || root.hasPrefix($0 + "/") }
            || (parts.count > 2 && parts[0] == "Users" && parts[2] == "Library")
            || FileTree.isInsidePackage(root)

        if root == "/" {
            let usersPath = tree.rootPath == "/" ? "/Users" : tree.rootPath + "/Users"
            if let users = tree.node(at: usersPath) {
                homes = tree.children(users).filter(tree.isDirectory).map(tree.path)
            } else {
                homes = []
            }
        } else if parts.first == "Users", parts.count == 1 {
            homes = tree.children(FileTree.root).filter(tree.isDirectory).map(tree.path)
        } else if parts.first == "Users", parts.count >= 2 {
            homes = ["/Users/" + parts[1]]
        } else {
            homes = []
        }

        scanned = Self.scanTree(tree: tree, now: now, mapper: mapper, homes: homes, isRootManaged: isRootManaged)
    }

    func nodes(for rule: IdeaRule) -> [NodeID] {
        if let found = scanned[rule.id] { return found }
        switch rule.match {
        case let .insideHome(folders, except):
            return homes.flatMap { home in
                folders.compactMap { tree.node(at: home + "/" + $0) }.flatMap { folder in
                    tree.children(folder).filter { node in
                        let name = tree.rawName(node)
                        return !except.contains(where: name.hasPrefix)
                    }
                }
            }
        case let .homeItems(items):
            return homes.flatMap { home in items.compactMap { tree.node(at: home + "/" + $0) } }
        default:
            return []
        }
    }

    private struct ScanState {
        let tree: FileTree
        let mapper: PathMapper
        let isRootManaged: Bool
        let managed: Set<NodeID>
        let oldCutoff: UInt32?
        var nodeModules: [NodeID] = []
        var rustTarget: [NodeID] = []
        var installers: [NodeID] = []
        var diskImages: [NodeID] = []
        var virtualMachines: [NodeID] = []
        var oldCandidates = BiggestItems(limit: 200)
        var trash: [NodeID] = []

        mutating func visitDirectory(_ node: NodeID, index: Int, parent: NodeID, parentMask: UInt8) -> UInt8 {
            var myMask = parentMask & ~0x40
            let len = Int(tree.nameLengths[index])
            if tree.isPackage(node) { myMask |= 0x03 }
            if (myMask & 0x01) == 0, managed.contains(node) { myMask |= 0x01 }

            if (myMask & 0x20) == 0, tree.isTrashName(node) {
                myMask |= 0x20
                trash.append(node)
            }
            if len == 9, IdeaFinder.hasName(node, IdeaFinder.downloadsBytes, in: tree) {
                myMask |= 0x40
            }
            if !isRootManaged, (myMask & 0x01) == 0 {
                if (myMask & 0x04) == 0, len == 12,
                   IdeaFinder.hasName(node, IdeaFinder.nodeModulesBytes, in: tree),
                   IdeaFinder.hasNonDirChild(parent, named: IdeaFinder.packageJsonBytes, in: tree)
                {
                    myMask |= 0x04
                    nodeModules.append(node)
                }
                if (myMask & 0x08) == 0, len == 6,
                   IdeaFinder.hasName(node, IdeaFinder.targetBytes, in: tree),
                   IdeaFinder.hasNonDirChild(parent, named: IdeaFinder.cargoTomlBytes, in: tree)
                {
                    myMask |= 0x08
                    rustTarget.append(node)
                }
            }
            if (myMask & 0x10) == 0, tree.totals[index] >= 500_000_000,
               IdeaFinder.isVirtualMachine(node, nameLength: len, in: tree)
            {
                myMask |= 0x10
                virtualMachines.append(node)
            }
            return myMask
        }

        mutating func visitFile(_ node: NodeID, index: Int, flag: FileTree.Flags, parentMask: UInt8) {
            if (parentMask & 0x40) != 0 {
                if tree.hasExtension(
                    node, keys: IdeaFinder.installerExtKeys, fallback: IdeaFinder.installerExtFallback
                ) {
                    installers.append(node)
                } else if tree.hasExtension(
                    node, keys: IdeaFinder.diskImageExtKeys, fallback: IdeaFinder.diskImageExtFallback
                ) {
                    diskImages.append(node)
                }
            }
            let total = tree.totals[index]
            if (parentMask & 0x10) == 0, total >= 500_000_000,
               IdeaFinder.isVirtualMachine(node, nameLength: Int(tree.nameLengths[index]), in: tree)
            {
                virtualMachines.append(node)
            }
            if !isRootManaged, (parentMask & 0x22) == 0, total >= 100_000_000,
               let oldCutoff, tree.newest[index] > 0, tree.newest[index] < oldCutoff,
               !flag.contains(.incomplete)
            {
                if oldCandidates.isFull, total < oldCandidates.threshold { return }
                let path = mapper.finderPath(tree.path(node))
                if !path.contains("/Library/"), !path.hasPrefix("/Applications/"),
                   !path.hasPrefix("/private/"), !path.hasPrefix("/usr/"), !path.hasPrefix("/opt/")
                {
                    oldCandidates.add(node, in: tree)
                }
            }
        }
    }

    /// Runs all full-tree rules in a single linear pass over the tree.
    private static func scanTree(
        tree: FileTree, now: Date, mapper: PathMapper, homes: [String], isRootManaged: Bool
    ) -> [String: [NodeID]] {
        let n = tree.count
        guard n > 1 else {
            return [
                "node-modules": [], "rust-target": [], "installers": [], "disk-images": [],
                "virtual-machines": [], "old-files": [], "trash": [],
            ]
        }

        let managed: Set<NodeID> = isRootManaged ? [] : Set(
            managedPlaces.compactMap { tree.node(atFinderPath: $0, mapper: mapper) }
                + homes.compactMap { tree.node(at: $0 + "/Library") }
        )
        let oldCutoff = Calendar.current.date(byAdding: .year, value: -1, to: now)
            .map { UInt32(clamping: Int64($0.timeIntervalSince1970)) }

        // Bitmask per directory propagated to descendants:
        // 0x01: inside managed or package, 0x02: inside package, 0x04: inside node_modules,
        // 0x08: inside rust target, 0x10: inside VM, 0x20: inside trash, 0x40: Downloads dir (not propagated).
        var masks = [UInt8](repeating: 0, count: n)
        if tree.isDirectory(FileTree.root), Self.hasName(FileTree.root, downloadsBytes, in: tree) {
            masks[0] = 0x40
        }

        var state = ScanState(
            tree: tree, mapper: mapper, isRootManaged: isRootManaged, managed: managed, oldCutoff: oldCutoff
        )
        for index in 1 ..< n {
            let flag = tree.flags[index]
            if flag.contains(.removed) { continue }
            let kind = tree.kinds[index]
            if kind == .synthetic { continue }
            let node = NodeID(index)
            let parent = tree.parents[index]
            let parentMask = masks[Int(parent)]
            if kind == .directory {
                masks[index] = state.visitDirectory(node, index: index, parent: parent, parentMask: parentMask)
            } else {
                state.visitFile(node, index: index, flag: flag, parentMask: parentMask)
            }
        }

        return [
            "node-modules": state.nodeModules,
            "rust-target": state.rustTarget,
            "installers": state.installers,
            "disk-images": state.diskImages,
            "virtual-machines": state.virtualMachines,
            "old-files": state.oldCandidates.sorted(in: tree),
            "trash": state.trash,
        ]
    }

    private static func isVirtualMachine(_ node: NodeID, nameLength: Int, in tree: FileTree) -> Bool {
        (nameLength == 10 && hasName(node, dockerRawBytes, in: tree))
            || tree.hasExtension(node, keys: vmExtKeys, fallback: vmExtFallback)
    }

    private static func hasName(_ node: NodeID, _ target: [UInt8], in tree: FileTree) -> Bool {
        target.withUnsafeBufferPointer { tree.nameEquals(node, $0) }
    }

    private static func hasNonDirChild(_ folder: NodeID, named target: [UInt8], in tree: FileTree) -> Bool {
        target.withUnsafeBufferPointer { buf in
            for child in tree.childRange(folder) {
                let idx = Int(child)
                if !tree.flags[idx].contains(.removed), tree.kinds[idx] != .directory, tree.nameEquals(child, buf) {
                    return true
                }
            }
            return false
        }
    }
}

// swiftlint:enable line_length
