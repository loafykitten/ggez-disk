import Foundation

/// The slices of the sunburst chart. Angles are fractions of a full turn, clockwise from the top.
public struct SunburstLayout: Sendable {
    public struct Segment: Sendable, Equatable {
        public enum Style: Sendable {
            case folder, file
            /// Many items too small to draw one by one.
            case merged
            /// Not something the user can open or remove.
            case locked
        }

        /// The item, or for a merged slice the folder that holds the small items.
        public var node: NodeID
        public var style: Style
        /// 1 is the innermost ring.
        public var ring: Int
        public var start: Double
        public var end: Double
        public var size: Int64
        /// Which of the root's slices this belongs to, biggest first. Decides the colour.
        public var branch: Int
        /// Position among its siblings, for telling neighbours apart.
        public var order: Int
        public var mergedCount: Int
    }

    public static let maximumRings = 5
    /// About half a degree. Anything thinner can't be seen or clicked.
    public static let smallestFraction = 0.0014

    public let id = UUID()
    public private(set) var segments: [Segment] = []
    public let root: NodeID
    public let totalSize: Int64
    private var rings: [[Int]] = Array(repeating: [], count: maximumRings + 1)
    private var nodeToSegment: [NodeID: Int] = [:]

    public init(
        tree: FileTree, root: NodeID, rings ringCount: Int = maximumRings,
        smallest: Double = smallestFraction
    ) {
        self.root = root
        totalSize = tree.size(root)
        guard totalSize > 0 else { return }
        let ringCount = min(max(1, ringCount), Self.maximumRings)
        var level = [Segment(
            node: root, style: .folder, ring: 0, start: 0, end: 1, size: totalSize, branch: 0, order: 0, mergedCount: 0
        )]
        // Ring by ring, so segments in each ring come out ordered by angle.
        for ring in 1 ... ringCount {
            var next: [Segment] = []
            for parent in level where parent.style == .folder {
                next += Self.split(parent, ring: ring, tree: tree, total: totalSize, smallest: smallest)
            }
            rings[ring].reserveCapacity(next.count)
            for segment in next {
                let index = segments.count
                rings[ring].append(index)
                if segment.style != .merged { nodeToSegment[segment.node] = index }
                segments.append(segment)
            }
            level = next
        }
    }

    private static func split(
        _ parent: Segment, ring: Int, tree: FileTree, total: Int64, smallest: Double
    ) -> [Segment] {
        let scale = 1 / Double(total)
        var large: [NodeID] = []
        var smallCount = 0
        var remaining = parent.size
        for child in tree.childRange(parent.node) {
            let idx = Int(child)
            if tree.flags[idx].contains(.removed) { continue }
            let size = tree.totals[idx]
            guard size > 0 else { continue }
            if Double(size) * scale >= smallest {
                large.append(child)
                remaining -= size
            } else {
                smallCount += 1
            }
        }
        var result: [Segment] = []
        var position = parent.start
        for (order, child) in tree.sortedBySize(large).enumerated() {
            let size = tree.size(child)
            let end = min(parent.end, position + Double(size) * scale)
            let style: Segment.Style = switch tree.kind(child) {
            case .synthetic: .locked
            case .directory: .folder
            default: .file
            }
            result.append(Segment(
                node: child, style: style, ring: ring, start: position, end: end, size: size,
                branch: ring == 1 ? order : parent.branch, order: order, mergedCount: 0
            ))
            position = end
        }
        if Double(remaining) * scale >= smallest {
            result.append(Segment(
                node: parent.node, style: .merged, ring: ring, start: position, end: parent.end, size: remaining,
                branch: ring == 1 ? large.count : parent.branch, order: large.count, mergedCount: smallCount
            ))
        }
        return result
    }

    /// The outermost ring in use.
    public var depth: Int {
        segments.last?.ring ?? 0
    }

    /// The segment at an angle, in constant-ish time.
    public func segment(ring: Int, fraction: Double) -> Segment? {
        guard ring >= 1, ring < rings.count, fraction >= 0, fraction <= 1 else { return nil }
        let indices = rings[ring]
        var low = 0, high = indices.count
        while low < high {
            let middle = (low + high) / 2
            if segments[indices[middle]].end <= fraction { low = middle + 1 } else { high = middle }
        }
        guard low < indices.count else { return nil }
        let found = segments[indices[low]]
        return found.start <= fraction ? found : nil
    }

    public func segment(for node: NodeID) -> Segment? {
        nodeToSegment[node].map { segments[$0] }
    }

    /// Ring-1 non-merged segments, for accessibility without scanning the entire chart.
    public var topRingSegments: [Segment] {
        rings[1].compactMap { index in
            let segment = segments[index]
            return segment.style == .merged ? nil : segment
        }
    }
}

/// Where rings are on screen, as fractions of the chart's radius.
public enum SunburstGeometry {
    public static let center = 0.30
    private static let widths = [0.20, 0.165, 0.135, 0.11, 0.09]

    /// Outer edge of a ring. 0 is the centre. Fractional rings are used while zooming.
    public static func radius(_ ring: Double) -> Double {
        if ring <= 0 { return max(0, center * (1 + ring)) }
        var result = center
        var left = ring
        for width in widths {
            result += width * min(1, left)
            left -= 1
            if left <= 0 { return result }
        }
        return result + left * (widths.last ?? 0)
    }

    /// How much larger a chart with few rings can be drawn in the same space.
    public static func scale(depth: Int) -> Double {
        min(1.4, 1 / radius(Double(max(1, depth))))
    }

    public enum Hit: Equatable, Sendable {
        case center
        case ring(Int, fraction: Double)
        case outside
    }

    /// `x` and `y` are measured from the chart's centre, with y pointing down.
    public static func hit(x: Double, y: Double, chartRadius: Double, rings: Int) -> Hit {
        guard chartRadius > 0 else { return .outside }
        let distance = (x * x + y * y).squareRoot() / chartRadius
        if distance < center { return .center }
        var turn = atan2(x, -y) / (2 * .pi)
        if turn < 0 { turn += 1 }
        for ring in 1 ... max(1, rings) where distance < radius(Double(ring)) {
            return .ring(ring, fraction: turn)
        }
        return .outside
    }
}

/// Everything needed to show one folder: its rows and its chart. Built away from the main thread.
public struct FolderContents: Sendable {
    public static let rowLimit = 300

    public var folder: NodeID
    public var rows: [NodeID]
    /// Items left out of `rows` because there are too many to be useful.
    public var hiddenCount: Int
    public var hiddenSize: Int64
    public var layout: SunburstLayout

    public init(tree: FileTree, folder: NodeID, showAll: Bool = false) {
        self.folder = folder
        let range = tree.childRange(folder)
        if showAll || range.count <= Self.rowLimit + 20 {
            var eligible: [NodeID] = []
            eligible.reserveCapacity(range.count)
            for child in range {
                let idx = Int(child)
                if !tree.flags[idx].contains(.removed), tree.kinds[idx] != .synthetic || tree.totals[idx] > 0 {
                    eligible.append(child)
                }
            }
            rows = tree.sortedBySize(eligible)
            hiddenCount = 0
            hiddenSize = 0
        } else {
            var biggest = BiggestItems(limit: Self.rowLimit)
            var eligibleCount = 0
            var totalEligibleSize: Int64 = 0
            for child in range {
                let idx = Int(child)
                if !tree.flags[idx].contains(.removed), tree.kinds[idx] != .synthetic || tree.totals[idx] > 0 {
                    eligibleCount += 1
                    totalEligibleSize += tree.totals[idx]
                    biggest.add(child, in: tree)
                }
            }
            if eligibleCount <= Self.rowLimit + 20 {
                var eligible: [NodeID] = []
                eligible.reserveCapacity(eligibleCount)
                for child in range {
                    let idx = Int(child)
                    if !tree.flags[idx].contains(.removed), tree.kinds[idx] != .synthetic || tree.totals[idx] > 0 {
                        eligible.append(child)
                    }
                }
                rows = tree.sortedBySize(eligible)
                hiddenCount = 0
                hiddenSize = 0
            } else {
                rows = biggest.sorted(in: tree)
                hiddenCount = eligibleCount - rows.count
                hiddenSize = totalEligibleSize - rows.reduce(0) { $0 + tree.size($1) }
            }
        }
        layout = SunburstLayout(tree: tree, root: folder)
    }
}
