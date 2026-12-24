import Foundation

/// What the saved scans say about how folders develop, beyond comparing just two of them.
public struct GrowthHistory: Sendable, Equatable {
    public struct Point: Sendable, Equatable {
        public var date: Date
        /// Nil if that scan couldn't read it.
        public var size: Int64?
    }

    public enum Pattern: Sendable, Equatable {
        /// Shrank a lot and then filled up again, this many times. `days` is the shortest time that took.
        case comesBack(times: Int, days: Double)
        /// Bigger, or the same, in every scan.
        case keepsGrowing
    }

    public struct Item: Sendable, Equatable, Identifiable {
        /// Names from the scanned folder down to the item.
        public var path: [String]
        public var isFolder: Bool
        public var pattern: Pattern
        /// How much came back or was added in total.
        public var amount: Int64
        /// Everything that was measured, so nobody has to believe a summary.
        public var points: [Point]

        public var id: [String] {
            path
        }
    }

    public static let smallestAmount: Int64 = 100_000_000
    /// With fewer scans there is no pattern to see.
    public static let fewestScans = 3

    public var items: [Item] = []
    public var scans = 0

    /// `summaries`: oldest first.
    public init(_ summaries: [(date: Date, summary: ScanSummary)], limit: Int = 60) {
        scans = summaries.count
        guard summaries.count >= Self.fewestScans else { return }
        var overlay = Overlay(scans: summaries.count, estimatedPlaces: summaries.map(\.summary.names.count).max() ?? 0)
        for (index, entry) in summaries.enumerated() {
            overlay.add(entry.summary, scan: index)
        }
        overlay.leaveOutUnreadable()
        let dates = summaries.map(\.date)
        // What the things inside a folder already explain, so it isn't told again for every folder above.
        var explained = [Int64](repeating: 0, count: overlay.names.count)
        var known: [Int] = []
        known.reserveCapacity(summaries.count)
        for place in overlay.names.indices.reversed() where overlay.kinds[place] != .synthetic {
            var accounted = explained[place]
            if place > 0, let found = overlay.pattern(at: place, dates: dates, known: &known),
               accounted < found.amount / 2
            {
                accounted = found.amount
                items.append(Item(
                    path: overlay.path(to: place), isFolder: overlay.kinds[place] == .folder, pattern: found.pattern,
                    amount: found.amount, points: zip(dates, overlay.sizes(at: place)).map { Point(date: $0, size: $1) }
                ))
            }
            if place > 0 { explained[overlay.parents[place]] += accounted }
        }
        items.sort { ($0.amount, $1.path.count) > ($1.amount, $0.path.count) }
        items = Array(items.prefix(limit))
    }
}

/// All scans laid over each other.
private struct Overlay {
    private struct Key: Hashable {
        var parent: Int
        var name: String
        var kind: ScanSummary.Kind
    }

    let scans: Int
    private(set) var parents: [Int] = []
    private(set) var names: [String] = []
    private(set) var kinds: [ScanSummary.Kind] = []
    /// One row of `scans` numbers per place. Things too small to be noted count as nothing.
    private var shown: [Int64] = []
    private var full: [Int64] = []
    /// Listed only in part or not at all. What was found in it still counts in the folders above.
    private var isUnreadable: [Bool] = []
    /// Propagated from ancestors, so checking whether a scan knew a place is one lookup.
    private var isUnknown: [Bool] = []
    private var scanHasUnreadable: [Bool]
    private var anyUnreadable = false
    private var places: [Key: Int] = [:]

    init(scans: Int, estimatedPlaces: Int = 0) {
        self.scans = scans
        scanHasUnreadable = [Bool](repeating: false, count: scans)
        if estimatedPlaces > 0 {
            let capacity = estimatedPlaces + estimatedPlaces / 4
            parents.reserveCapacity(capacity)
            names.reserveCapacity(capacity)
            kinds.reserveCapacity(capacity)
            shown.reserveCapacity(capacity * scans)
            full.reserveCapacity(capacity * scans)
            isUnreadable.reserveCapacity(capacity * scans)
            places.reserveCapacity(capacity)
        }
    }

    mutating func add(_ summary: ScanSummary, scan: Int) {
        let count = summary.names.count
        var mine = [Int](repeating: 0, count: count)
        let hasUnreadable = !summary.unreadable.isEmpty
        if hasUnreadable {
            scanHasUnreadable[scan] = true
            anyUnreadable = true
        }
        // Later scans usually visit folders in nearly the same order, so check the predicted slot
        // before hashing the name into the dictionary.
        var shift = 0
        for index in 0 ..< count {
            let parent = index == 0 ? -1 : mine[Int(summary.parents[index])]
            let name = summary.names[index]
            let kind = summary.kinds[index]
            let place: Int
            let guess = index + shift
            if scan > 0, guess >= 0, guess < names.count,
               parents[guess] == parent, kinds[guess] == kind, names[guess] == name
            {
                place = guess
            } else {
                let key = Key(parent: parent, name: name, kind: kind)
                if let known = places[key] {
                    place = known
                    shift = place - index
                } else {
                    place = names.count
                    places[key] = place
                    parents.append(parent)
                    names.append(name)
                    kinds.append(kind)
                    shown.append(contentsOf: repeatElement(0, count: scans))
                    full.append(contentsOf: repeatElement(0, count: scans))
                    isUnreadable.append(contentsOf: repeatElement(false, count: scans))
                }
            }
            mine[index] = place
            let slot = place * scans + scan
            if hasUnreadable, summary.unreadable.contains(Int32(index)) {
                isUnreadable[slot] = true
            }
            shown[slot] = summary.sizes[index]
            full[slot] = summary.fullSizes[index]
        }
    }

    /// A folder that one scan could read and another couldn't would look like it emptied and filled up.
    /// So for everything above it, it doesn't count in any scan.
    mutating func leaveOutUnreadable() {
        guard anyUnreadable else { return }
        // Parents always come before children, so one top-down pass propagates unreadable ancestors.
        isUnknown = isUnreadable
        var isInside = [Bool](repeating: false, count: names.count)
        for place in names.indices {
            let parent = parents[place], row = place * scans
            if parent >= 0 {
                let parentRow = parent * scans
                for scan in 0 ..< scans where scanHasUnreadable[scan] && isUnknown[parentRow + scan] {
                    isUnknown[row + scan] = true
                }
                if isInside[parent] {
                    isInside[place] = true
                    continue
                }
            }
            var unreadableHere = false
            for scan in 0 ..< scans where scanHasUnreadable[scan] && isUnreadable[row + scan] {
                unreadableHere = true
                break
            }
            guard unreadableHere else { continue }
            isInside[place] = true
            for scan in 0 ..< scans {
                let size = shown[row + scan], whole = full[row + scan]
                guard size != 0 || whole != 0 else { continue }
                var above = parent
                while above >= 0 {
                    let index = above * scans + scan
                    shown[index] = max(0, shown[index] - size)
                    full[index] = max(0, full[index] - whole)
                    above = parents[above]
                }
            }
        }
    }

    /// Unknown when the item or any folder above it couldn't be read.
    private func isKnown(_ place: Int, _ scan: Int) -> Bool {
        !anyUnreadable || !isUnknown[place * scans + scan]
    }

    func sizes(at place: Int) -> [Int64?] {
        let row = place * scans
        return (0 ..< scans).map { isKnown(place, $0) ? shown[row + $0] : nil }
    }

    func path(to place: Int) -> [String] {
        var parts: [String] = [], current = place
        while current > 0 {
            parts.append(names[current])
            current = parents[current]
        }
        return parts.reversed()
    }

    func pattern(
        at place: Int, dates: [Date], known: inout [Int]
    ) -> (pattern: GrowthHistory.Pattern, amount: Int64)? {
        let row = place * scans
        // Most places never had enough in them. Skip those before doing any work.
        var bigEnough = false
        for scan in 0 ..< scans where shown[row + scan] >= GrowthHistory.smallestAmount {
            bigEnough = true
            break
        }
        guard bigEnough else { return nil }
        known.removeAll(keepingCapacity: true)
        if !anyUnreadable {
            for scan in 0 ..< scans {
                known.append(scan)
            }
        } else {
            for scan in 0 ..< scans where !isUnknown[row + scan] {
                known.append(scan)
            }
        }
        guard known.count >= GrowthHistory.fewestScans else { return nil }
        // Storage shared between copies can change owner without anything growing. Then only one of
        // the two ways of counting moves, so the smaller change is the believable one.
        if let first = cycles(in: shown, row: row, known: known, dates: dates),
           let second = cycles(in: full, row: row, known: known, dates: dates)
        {
            return (
                .comesBack(times: min(first.times, second.times), days: max(first.days, second.days)),
                min(first.amount, second.amount)
            )
        }
        let firstGrowth = steadyGrowth(in: shown, row: row, known: known)
        guard firstGrowth >= GrowthHistory.smallestAmount else { return nil }
        let growth = min(firstGrowth, steadyGrowth(in: full, row: row, known: known))
        return growth >= GrowthHistory.smallestAmount ? (.keepsGrowing, growth) : nil
    }

    /// Times it lost at least a third of its size and then got at least half of that back.
    private func cycles(
        in sizes: [Int64], row: Int, known: [Int], dates: [Date]
    ) -> (times: Int, days: Double, amount: Int64)? {
        var times = 0, amount: Int64 = 0, days = Double.infinity
        let first = known[0]
        var peak = sizes[row + first], low = peak, lowDate = dates[first], isDown = false
        for idx in 1 ..< known.count {
            let scan = known[idx]
            let size = sizes[row + scan], date = dates[scan]
            if !isDown {
                if size > peak { peak = size }
                if peak - size >= GrowthHistory.smallestAmount, peak - size >= peak / 3 { (isDown, low, lowDate) = (
                    true,
                    size,
                    date
                ) }
            } else if size <= low {
                (low, lowDate) = (size, date)
            } else if size - low >= max((peak - low) / 2, GrowthHistory.smallestAmount) {
                times += 1
                amount += size - low
                days = min(days, date.timeIntervalSince(lowDate) / 86400)
                (isDown, peak) = (false, size)
            }
        }
        return times > 0 ? (times, days, amount) : nil
    }

    private func steadyGrowth(in sizes: [Int64], row: Int, known: [Int]) -> Int64 {
        var steps = 0
        var before = sizes[row + known[0]]
        for idx in 1 ..< known.count {
            let after = sizes[row + known[idx]]
            // A little less now and then is still growing.
            if after < before - before / 50 { return 0 }
            if after - before >= GrowthHistory.smallestAmount / 10 { steps += 1 }
            before = after
        }
        return steps >= 2 ? before - sizes[row + known[0]] : 0
    }
}
