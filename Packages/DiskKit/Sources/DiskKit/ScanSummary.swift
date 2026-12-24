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

    public init(_ tree: FileTree) {
        // Children come after their folder in the tree, so one backwards pass adds everything up.
        var full = [Int64](repeating: 0, count: tree.count)
        for index in stride(from: tree.count - 1, through: 0, by: -1) where !tree.flags[index].contains(.removed) {
            if tree.kinds[index] != .directory { full[index] = tree.allocatedSizes[index] }
            if index > 0 { full[Int(tree.parents[index])] += full[index] }
        }
        var places = [Int32](repeating: -1, count: tree.count)
        for index in 0 ..< tree.count where !tree.flags[index].contains(.removed) {
            let parent = index == 0 ? -1 : places[Int(tree.parents[index])]
            guard index == 0 || parent >= 0 else { continue }
            let size = tree.totals[index], larger = max(size, full[index])
            let kind: Kind
            switch tree.kinds[index] {
            case .directory:
                // Unreadable folders are kept at any size, and so is the way to them.
                guard index == 0 || larger >= Self.smallestFolder || tree.flags[index].contains(.incomplete)
                else { continue }
                kind = .folder
            case .synthetic: kind = .synthetic
            default:
                guard larger >= Self.smallestFile else { continue }
                kind = .file
            }
            places[index] = Int32(names.count)
            if tree.flags[index].contains(.unreadable) { unreadable.insert(Int32(names.count)) }
            parents.append(parent)
            names.append(index == 0 ? "" : tree.rawName(NodeID(index)))
            sizes.append(size)
            fullSizes.append(full[index])
            kinds.append(kind)
        }
    }

    public var totalSize: Int64 {
        sizes.first ?? 0
    }

    /// Guards against a damaged file.
    public var isValid: Bool {
        let count = names.count
        return count > 0 && [parents.count, sizes.count, fullSizes.count, kinds.count].allSatisfy { $0 == count }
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

    public init(from old: ScanSummary, to new: ScanSummary, limit: Int = 100) {
        var merged = MergedSummary(old, new)
        merged.leaveOutUnreadable()
        newlyReadable = merged.newlyReadable
        noLongerReadable = merged.noLongerReadable
        // For a whole drive, this is the change in used space. What couldn't be read is part of
        // "not accounted for" there, so the total holds either way.
        let isDrive = merged.hasSynthetic
        total = isDrive ? new.totalSize - old.totalSize : merged.after[0] - merged.before[0]
        grew = merged.explain(isGrowth: true, limit: limit)
        shrank = merged.explain(isGrowth: false, limit: limit)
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
    private var isInOld: [Bool] = []
    private var isInNew: [Bool] = []
    private var wasUnreadable: [Bool] = []
    private var isUnreadable: [Bool] = []
    private var children: [[Int]] = []
    private var isLeftOut: [Bool] = []
    private(set) var newlyReadable: Int64 = 0
    private(set) var noLongerReadable: Int64 = 0

    private struct Key: Hashable {
        var parent: Int
        var name: String
        var kind: ScanSummary.Kind
    }

    init(_ old: ScanSummary, _ new: ScanSummary) {
        var places: [Key: Int] = [:]
        add(old, isOld: true, &places)
        add(new, isOld: false, &places)
        isLeftOut = Array(repeating: false, count: names.count)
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
                children.append([])
                if parent >= 0 { children[parent].append(place) }
            }
            mine.append(place)
            let isBlocked = summary.unreadable.contains(Int32(index))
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
    }

    var hasSynthetic: Bool {
        kinds.contains(.synthetic)
    }

    /// A folder that only one scan could read would look like it appeared or vanished. Takes such
    /// folders out of everything that contains them.
    mutating func leaveOutUnreadable() {
        // Parents come before children in each scan, but not in the merged list, so walk down.
        var stack = [0]
        while let place = stack.popLast() {
            guard wasUnreadable[place] != isUnreadable[place], isInOld[place], isInNew[place] else {
                stack += children[place]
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
        return max(0, min((after[place] - before[place]) * sign, (fullAfter[place] - fullBefore[place]) * sign))
    }

    /// The most specific items that explain the change: goes into a folder only while a few things
    /// inside it account for most of what happened.
    func explain(isGrowth: Bool, limit: Int) -> [ScanComparison.Change] {
        let smallest = ScanComparison.smallestChange
        let ignoresUnaccounted = newlyReadable > 0 || noLongerReadable > 0
        var result: [ScanComparison.Change] = []
        // The scanned folder itself is never the answer, so start with what's in it.
        var stack = children[0]
        while let place = stack.popLast() {
            let amount = change(place, isGrowth: isGrowth)
            guard amount >= smallest, !isLeftOut[place] else { continue }
            // Folders that became readable come out of "not accounted for".
            if ignoresUnaccounted, kinds[place] == .synthetic, names[place] == VolumeScan.unaccountedName { continue }
            if kinds[place] == .folder, !FileTree.isUnitName(names[place]) {
                let main = children[place].filter { child in
                    let part = change(child, isGrowth: isGrowth)
                    return !isLeftOut[child] && part >= smallest && Double(part) >= Double(amount) * 0.1
                }
                let explained = main.reduce(0) { $0 + change($1, isGrowth: isGrowth) }
                if Double(explained) >= Double(amount) * 0.7 {
                    stack += main
                    continue
                }
            }
            let isThere = isGrowth ? isInOld[place] : isInNew[place]
            result.append(.init(
                path: path(place), before: max(0, before[place]), after: max(0, after[place]), amount: amount,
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
