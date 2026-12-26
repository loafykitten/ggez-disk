import Foundation

/// The sizes worth remembering from a scan, small enough to keep for later comparison.
///
/// Holds folders of at least 1 MB, files of at least 10 MB, and every folder that couldn't be read.
/// Stored as flat lists, because folders can be nested more deeply than decoders allow.
public struct ScanSummary: Codable, Sendable, Equatable {
    public static let smallestFolder: Int64 = 1_000_000
    public static let smallestFile: Int64 = 10_000_000

    enum Kind: UInt8, Codable {
        case folder, file, synthetic
    }

    /// Index of the containing folder. Folders always come before what's inside them.
    var parents: [Int32] = []
    var names: [String] = []
    /// As shown in the app, with shared storage counted once.
    var sizes: [Int64] = []
    /// With every copy counted. Tells real growth from storage that merely changed owner.
    var fullSizes: [Int64] = []
    var kinds: [Kind] = []
    var unreadable: Set<Int32> = []
    /// Space in use on the whole drive, measured by macOS. Only for scans of a drive.
    public var used: Int64?

    /// Which data the big files hold, and where it was counted. Lets a comparison follow data that
    /// was moved, or whose space is counted at another copy now.
    struct CountedData: Codable, Equatable {
        var id: UInt64
        var size: Int64
        var place: Int32
    }

    var counted: [CountedData] = []

    public init(_ tree: FileTree, used: Int64? = nil) {
        self.used = used
        let n = tree.count
        guard n > 0 else { return }
        // Children come after their folder in the tree, so one backwards pass adds everything up.
        var full = [Int64](repeating: 0, count: n)
        for info in tree.shared {
            let idx = Int(info.node)
            if !tree.flags[idx].contains(.removed), tree.flags[idx].contains(.sharedCopy) {
                full[idx] = info.allocatedSize
            }
        }
        tree.flags.withUnsafeBufferPointer { flagsBuf in
            tree.kinds.withUnsafeBufferPointer { kindsBuf in
                tree.totals.withUnsafeBufferPointer { totalsBuf in
                    tree.parents.withUnsafeBufferPointer { parentsBuf in
                        full.withUnsafeMutableBufferPointer { fullBuf in
                            var index = n - 1
                            while index >= 0 {
                                let flag = flagsBuf[index]
                                if !flag.contains(.removed) {
                                    if kindsBuf[index] != .directory, !flag.contains(.sharedCopy) {
                                        fullBuf[index] = totalsBuf[index]
                                    }
                                    if index > 0 { fullBuf[Int(parentsBuf[index])] += fullBuf[index] }
                                }
                                index -= 1
                            }
                        }
                    }
                }
            }
        }
        var places = [Int32](repeating: -1, count: n)
        tree.flags.withUnsafeBufferPointer { flagsBuf in
            tree.kinds.withUnsafeBufferPointer { kindsBuf in
                tree.totals.withUnsafeBufferPointer { totalsBuf in
                    tree.parents.withUnsafeBufferPointer { parentsBuf in
                        for index in 0 ..< n {
                            let flag = flagsBuf[index]
                            if flag.contains(.removed) { continue }
                            let kindRaw = kindsBuf[index]
                            let parent = index == 0 ? -1 : places[Int(parentsBuf[index])]
                            if index == 0 || parent >= 0 {
                                let size = totalsBuf[index], larger = max(size, full[index])
                                let kind: Kind? = switch kindRaw {
                                case .directory:
                                    // Unreadable folders are kept at any size, and so is the way to them.
                                    index == 0 || larger >= Self.smallestFolder || flag.contains(.incomplete)
                                        ? .folder : nil
                                case .synthetic: .synthetic
                                default:
                                    larger >= Self.smallestFile ? .file : nil
                                }
                                if let kind {
                                    let place = Int32(names.count)
                                    places[index] = place
                                    if flag.contains(.unreadable) { unreadable.insert(place) }
                                    parents.append(parent)
                                    names.append(index == 0 ? "" : tree.rawName(NodeID(index)))
                                    sizes.append(size)
                                    fullSizes.append(full[index])
                                    kinds.append(kind)
                                }
                            }
                            if kindRaw == .file, !flag.contains(.sharedCopy) {
                                let alloc = totalsBuf[index]
                                if alloc >= Self.smallestFile
                                    || (alloc >= Self.smallestFolder && flag.contains(.hasSharedEntry))
                                {
                                    let cid = tree.cloneID(at: index)
                                    if cid != 0 {
                                        // The file itself if it's listed, or else the closest folder that is.
                                        var node = index
                                        while places[node] < 0, node > 0 {
                                            node = Int(parentsBuf[node])
                                        }
                                        if places[node] >= 0 {
                                            counted.append(.init(id: cid, size: alloc, place: places[node]))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// Big files, and smaller ones that share storage. Only on drives that give data a lasting ID.
    static func isTracked(_ node: NodeID, in tree: FileTree) -> Bool {
        let index = Int(node)
        guard tree.kinds[index] == .file, tree.cloneID(at: index) != 0,
              tree.flags[index].isDisjoint(with: [.removed, .sharedCopy]), tree.totals[index] >= smallestFolder
        else { return false }
        return tree.totals[index] >= smallestFile || tree.flags[index].contains(.hasSharedEntry)
    }

    public var totalSize: Int64 {
        sizes.first ?? 0
    }

    /// Guards against a damaged file.
    public var isValid: Bool {
        let count = names.count
        return count > 0 && [parents.count, sizes.count, fullSizes.count, kinds.count].allSatisfy { $0 == count }
            && counted.allSatisfy { $0.place >= 0 && Int($0.place) < count }
            && parents[0] == -1 && parents.indices.dropFirst().allSatisfy { parents[$0] >= 0 && Int(parents[$0]) < $0 }
    }
}

/// What changed between two scans of the same place.
public struct ScanComparison: Sendable, Equatable {
    public struct Change: Sendable, Equatable, Identifiable {
        /// Names from the scanned folder down to the item.
        public var path: [String]
        public var before: Int64
        public var after: Int64
        /// How much it grew or shrank, leaving out storage that only changed owner.
        public var amount: Int64
        /// Not in the other scan, or too small to have been noted.
        public var isOnlyInOne: Bool
        public var isFolder: Bool
        public var isSynthetic: Bool

        public var id: [String] {
            path
        }
    }

    /// Smaller changes are noise.
    public static let smallestChange: Int64 = 10_000_000

    /// Biggest first. Items never overlap, so nothing is counted twice.
    public var grew: [Change] = []
    public var shrank: [Change] = []
    /// Change of the whole, as far as both scans could see.
    public var total: Int64 = 0
    /// Size of folders that could be read in only one of the scans. Says nothing about growth.
    public var newlyReadable: Int64 = 0
    public var noLongerReadable: Int64 = 0

    /// `tree` is the scan that `new` was made from.
    public init(from old: ScanSummary, to new: ScanSummary, of tree: FileTree, limit: Int = 100) {
        var merged = MergedSummary(old, new)
        merged.leaveOutUnreadable()
        merged.followData(from: old, to: new, of: tree)
        newlyReadable = merged.newlyReadable
        noLongerReadable = merged.noLongerReadable
        // For a whole drive, macOS knows better than the sum of its files.
        total = if let before = old.used, let after = new.used {
            after - before
        } else {
            merged.after[0] - merged.before[0]
        }
        let (order, unitFlags) = merged.traversalOrderAndUnits()
        grew = merged.explain(isGrowth: true, limit: limit, order: order, unitFlags: unitFlags)
        shrank = merged.explain(isGrowth: false, limit: limit, order: order, unitFlags: unitFlags)
    }
}

/// Both scans laid over each other.
private struct MergedSummary {
    private(set) var parents: [Int] = []
    private(set) var names: [String] = []
    private(set) var kinds: [ScanSummary.Kind] = []
    private(set) var before: [Int64] = []
    private(set) var after: [Int64] = []
    private var fullBefore: [Int64] = []
    private var fullAfter: [Int64] = []
    /// The same, with moved data put back where it was.
    private var fullAfterMoves: [Int64] = []
    /// What the scans really showed, for display.
    private var seenBefore: [Int64] = []
    private var seenAfter: [Int64] = []
    private var isInOld: [Bool] = []
    private var isInNew: [Bool] = []
    private var wasUnreadable: [Bool] = []
    private var isUnreadable: [Bool] = []
    /// Flat linked list of children per place, avoiding one array allocation per node.
    private var firstChild: [Int] = []
    private var nextSibling: [Int] = []
    private var isLeftOut: [Bool] = []
    /// Where each item of the old and new summary ended up.
    private var placesInOld: [Int] = []
    private var placesInNew: [Int] = []
    private(set) var newlyReadable: Int64 = 0
    private(set) var noLongerReadable: Int64 = 0

    private struct Key: Hashable {
        var parent: Int
        var name: String
        var kind: ScanSummary.Kind
    }

    init(_ old: ScanSummary, _ new: ScanSummary) {
        let estimated = max(old.names.count, new.names.count)
        parents.reserveCapacity(estimated)
        names.reserveCapacity(estimated)
        kinds.reserveCapacity(estimated)
        before.reserveCapacity(estimated)
        after.reserveCapacity(estimated)
        fullBefore.reserveCapacity(estimated)
        fullAfter.reserveCapacity(estimated)
        isInOld.reserveCapacity(estimated)
        isInNew.reserveCapacity(estimated)
        wasUnreadable.reserveCapacity(estimated)
        isUnreadable.reserveCapacity(estimated)
        firstChild.reserveCapacity(estimated)
        nextSibling.reserveCapacity(estimated)
        var places: [Key: Int] = [:]
        places.reserveCapacity(estimated + min(old.names.count, new.names.count) / 4)
        add(old, isOld: true, &places)
        add(new, isOld: false, &places)
        isLeftOut = Array(repeating: false, count: names.count)
        (seenBefore, seenAfter) = (before, after)
    }

    private func forEachChild(of place: Int, _ body: (Int) -> Void) {
        var child = firstChild[place]
        while child >= 0 {
            body(child)
            child = nextSibling[child]
        }
    }

    /// Data that is still on the drive but counted somewhere else hasn't grown or shrunk. Counts it
    /// at its old place in both scans.
    mutating func followData(from old: ScanSummary, to new: ScanSummary, of tree: FileTree) {
        fullAfterMoves = fullAfter
        guard !old.counted.isEmpty else { return }
        var before: [UInt64: ScanSummary.CountedData] = [:]
        before.reserveCapacity(old.counted.count)
        for data in old.counted {
            before[data.id] = data
        }
        var known = Set<UInt64>()
        known.reserveCapacity(min(old.counted.count, new.counted.count))
        func move(_ size: Int64, id: UInt64, to newPlace: Int) {
            guard let data = before[id], known.insert(id).inserted else { return }
            let oldPlace = placesInOld[Int(data.place)], size = min(size, data.size)
            guard oldPlace != newPlace else { return }
            // Places that only one scan could read are out of the sums already.
            if !isLeftOutAnywhere(newPlace) { add(-size, from: newPlace) }
            if !isLeftOutAnywhere(oldPlace) { add(size, from: oldPlace) }
        }
        for data in new.counted {
            move(data.size, id: data.id, to: placesInNew[Int(data.place)])
        }
        // A file that used to share its storage may be too small to be tracked now.
        guard known.count < before.count else { return }
        var path: [NodeID: Int] = [0: 0]
        for index in 0 ..< tree.count {
            let flag = tree.flags[index]
            guard tree.kinds[index] == .file,
                  flag.isDisjoint(with: [.removed, .sharedCopy])
            else { continue }
            let cloneID = tree.cloneID(at: index)
            guard cloneID != 0, !known.contains(cloneID), before[cloneID] != nil else { continue }
            move(tree.totals[index], id: cloneID, to: place(of: NodeID(index), in: tree, &path))
        }
    }

    private mutating func add(_ size: Int64, from place: Int) {
        var current = place
        while current >= 0 {
            after[current] += size
            fullAfterMoves[current] += size
            current = parents[current]
        }
    }

    /// The listed item that contains a file, or is it.
    private func place(of node: NodeID, in tree: FileTree, _ known: inout [NodeID: Int]) -> Int {
        var result = 0
        for step in tree.ancestors(node).reversed().dropFirst() + [node] {
            if let next = known[step] {
                result = next
                continue
            }
            let name = tree.rawName(step), kind: ScanSummary.Kind = tree.isDirectory(step) ? .folder : .file
            var found = -1
            forEachChild(of: result) { child in
                if found < 0, names[child] == name, kinds[child] == kind { found = child }
            }
            guard found >= 0 else { return result }
            known[step] = found
            result = found
        }
        return result
    }

    private func isLeftOutAnywhere(_ place: Int) -> Bool {
        var current = place
        while current >= 0 {
            if isLeftOut[current] { return true }
            current = parents[current]
        }
        return false
    }

    private mutating func add(_ summary: ScanSummary, isOld: Bool, _ places: inout [Key: Int]) {
        var mine: [Int] = []
        mine.reserveCapacity(summary.names.count)
        for index in summary.names.indices {
            let parent = index == 0 ? -1 : mine[Int(summary.parents[index])]
            let key = Key(parent: parent, name: summary.names[index], kind: summary.kinds[index])
            let place = places[key] ?? names.count
            if place == names.count {
                places[key] = place
                parents.append(parent)
                names.append(key.name)
                kinds.append(key.kind)
                before.append(0)
                after.append(0)
                fullBefore.append(0)
                fullAfter.append(0)
                isInOld.append(false)
                isInNew.append(false)
                wasUnreadable.append(false)
                isUnreadable.append(false)
                firstChild.append(-1)
                if parent >= 0 {
                    nextSibling.append(firstChild[parent])
                    firstChild[parent] = place
                } else {
                    nextSibling.append(-1)
                }
            }
            mine.append(place)
            let isBlocked = !summary.unreadable.isEmpty && summary.unreadable.contains(Int32(index))
            if isOld {
                (before[place], fullBefore[place], isInOld[place]) = (
                    summary.sizes[index],
                    summary.fullSizes[index],
                    true
                )
                wasUnreadable[place] = isBlocked
            } else {
                (after[place], fullAfter[place], isInNew[place]) = (
                    summary.sizes[index],
                    summary.fullSizes[index],
                    true
                )
                isUnreadable[place] = isBlocked
            }
        }
        if isOld { placesInOld = mine } else { placesInNew = mine }
    }

    /// A folder that only one scan could read would look like it appeared or vanished. Takes such
    /// folders out of everything that contains them.
    mutating func leaveOutUnreadable() {
        // Parents come before children in each scan, but not in the merged list, so walk down.
        var stack = [0]
        while let place = stack.popLast() {
            guard wasUnreadable[place] != isUnreadable[place], isInOld[place], isInNew[place] else {
                forEachChild(of: place) { stack.append($0) }
                continue
            }
            isLeftOut[place] = true
            let (sizeBefore, sizeAfter) = (before[place], after[place])
            let (allBefore, allAfter) = (fullBefore[place], fullAfter[place])
            if wasUnreadable[place] {
                newlyReadable += max(0, sizeAfter - sizeBefore)
            } else {
                noLongerReadable += max(0, sizeBefore - sizeAfter)
            }
            var current = place
            while current >= 0 {
                before[current] -= sizeBefore
                after[current] -= sizeAfter
                fullBefore[current] -= allBefore
                fullAfter[current] -= allAfter
                current = parents[current]
            }
        }
    }

    /// How much a folder really grew (or shrank), as a positive number.
    ///
    /// When one of several linked copies is deleted, its space is counted at another copy from then
    /// on. That changes the counted size but not the full size. A new clone does the opposite.
    /// Only what both agree on is a real change.
    private func change(_ place: Int, isGrowth: Bool) -> Int64 {
        let sign: Int64 = isGrowth ? 1 : -1
        // Data counted here now may have been moved here, or this may be a copy that was here all
        // along. Either explanation will do.
        let full = max(
            (fullAfter[place] - fullBefore[place]) * sign,
            (fullAfterMoves[place] - fullBefore[place]) * sign
        )
        return max(0, min((after[place] - before[place]) * sign, full))
    }

    func traversalOrderAndUnits() -> (order: [Int], unitFlags: [Bool]) {
        var order: [Int] = []
        order.reserveCapacity(names.count)
        var stack = [0]
        while let place = stack.popLast() {
            order.append(place)
            forEachChild(of: place) { stack.append($0) }
        }
        var unitFlags = [Bool](repeating: false, count: names.count)
        for place in names.indices {
            unitFlags[place] = kinds[place] != .folder || (place != 0 && FileTree.isUnitName(names[place]))
        }
        return (order, unitFlags)
    }

    /// The change of each item, or of the things inside it if those add up to more. A folder where
    /// one big file replaced another hasn't changed in size, but something did happen in it.
    private func activity(isGrowth: Bool, order: [Int], unitFlags: [Bool]) -> [Int64] {
        var result = [Int64](repeating: 0, count: names.count)
        for place in order.reversed() where !isLeftOut[place] {
            let own = change(place, isGrowth: isGrowth)
            if unitFlags[place] {
                result[place] = own
            } else {
                var sum: Int64 = 0
                forEachChild(of: place) { sum += result[$0] }
                result[place] = max(own, sum)
            }
            // Files under 10 MB weren't noted, so one that turns up may have been there all along.
            let isInBoth = isInOld[place] && isInNew[place]
            if kinds[place] == .file, !isInBoth, own < ScanSummary.smallestFile * 2 { result[place] = 0 }
        }
        return result
    }

    /// The most specific items that explain the change: goes into a folder only while a few things
    /// inside it account for most of what happened.
    func explain(
        isGrowth: Bool, limit: Int, order: [Int], unitFlags: [Bool]
    ) -> [ScanComparison.Change] {
        let smallest = ScanComparison.smallestChange
        let ignoresUnaccounted = newlyReadable > 0 || noLongerReadable > 0
        let activity = activity(isGrowth: isGrowth, order: order, unitFlags: unitFlags)
        var result: [ScanComparison.Change] = []
        // The scanned folder itself is never the answer, so start with what's in it.
        var stack: [Int] = []
        forEachChild(of: 0) { stack.append($0) }
        var main: [Int] = []
        while let place = stack.popLast() {
            guard activity[place] >= smallest else { continue }
            // Folders that became readable come out of "not accounted for".
            if ignoresUnaccounted, kinds[place] == .synthetic, names[place] == VolumeScan.unaccountedName { continue }
            let amount = change(place, isGrowth: isGrowth)
            if !unitFlags[place] {
                main.removeAll(keepingCapacity: true)
                var explained: Int64 = 0
                let minShare = Double(amount) * 0.1
                forEachChild(of: place) { child in
                    let act = activity[child]
                    if act >= smallest, Double(act) >= minShare {
                        main.append(child)
                        explained += act
                    }
                }
                if !main.isEmpty, amount < smallest || Double(explained) >= Double(amount) * 0.7 {
                    stack.append(contentsOf: main)
                    continue
                }
            }
            guard amount >= smallest else { continue }
            let isThere = isGrowth ? isInOld[place] : isInNew[place]
            result.append(.init(
                path: path(place), before: seenBefore[place], after: seenAfter[place], amount: amount,
                isOnlyInOne: !isThere, isFolder: kinds[place] == .folder, isSynthetic: kinds[place] == .synthetic
            ))
        }
        result.sort { $0.amount != $1.amount ? $0.amount > $1.amount : $0.path.lexicographicallyPrecedes($1.path) }
        return Array(result.prefix(limit))
    }

    private func path(_ place: Int) -> [String] {
        var result: [String] = []
        var current = place
        while current > 0 {
            result.append(names[current])
            current = parents[current]
        }
        return result.reversed()
    }
}
