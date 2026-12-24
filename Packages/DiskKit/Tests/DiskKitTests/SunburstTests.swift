@testable import DiskKit
import Testing

struct SunburstTests {
    private func tree() -> FileTree {
        var tree = FileTree(rootPath: "/r")
        let first = tree.appendChildren([item("big", folder: true), item("half", 500), item("zero", 0)], to: 0)
        tree.appendChildren([item("x", 300), item("y", 200)] + (0 ..< 1000).map { item("t\($0)", 0) }, to: first)
        tree.refresh()
        return tree
    }

    @Test func `slices fill their parent in order`() {
        let layout = SunburstLayout(tree: tree(), root: 0)
        let first = layout.segments.filter { $0.ring == 1 }
        #expect(first.map(\.size) == [500, 500])
        #expect(first[0].start == 0 && first[0].end == 0.5 && first[1].end == 1)
        let second = layout.segments.filter { $0.ring == 2 }
        #expect(second.map(\.size) == [300, 200])
        #expect(second.allSatisfy { $0.branch == 0 })
        #expect(second.last?.end == 0.5)
    }

    @Test func `small items merge and nothing is lost`() throws {
        var tree = FileTree(rootPath: "/r")
        tree.appendChildren([item("big", 900_000)] + (0 ..< 1000).map { item("t\($0)", 100) }, to: 0)
        tree.refresh()
        let layout = SunburstLayout(tree: tree, root: 0)
        #expect(layout.segments.count == 2)
        let merged = try #require(layout.segments.last)
        #expect(merged.style == .merged)
        #expect(merged.mergedCount == 1000)
        #expect(merged.size == 100_000)
        #expect(layout.segments.reduce(0) { $0 + $1.size } == tree.size(0))
    }

    @Test func `empty folder has no slices`() {
        var tree = FileTree(rootPath: "/r")
        tree.refresh()
        #expect(SunburstLayout(tree: tree, root: 0).segments.isEmpty)
    }

    @Test func `hit testing at the edges`() {
        let layout = SunburstLayout(tree: tree(), root: 0)
        let big = 1 as NodeID, half = 2 as NodeID
        #expect(layout.segment(ring: 1, fraction: 0)?.node == big)
        #expect(layout.segment(ring: 1, fraction: 0.4999)?.node == big)
        #expect(layout.segment(ring: 1, fraction: 0.5)?.node == half)
        #expect(layout.segment(ring: 1, fraction: 0.99999)?.node == half)
        #expect(layout.segment(ring: 2, fraction: 0.75) == nil) // Nothing outside a file.
        #expect(layout.segment(ring: 0, fraction: 0.1) == nil)
        #expect(layout.segment(ring: 9, fraction: 0.1) == nil)
    }

    @Test func `points map to angles`() {
        func hit(_ x: Double, _ y: Double) -> SunburstGeometry.Hit {
            SunburstGeometry.hit(x: x, y: y, chartRadius: 100, rings: 5)
        }
        #expect(hit(0, 0) == .center)
        #expect(hit(0, -40) == .ring(1, fraction: 0)) // Straight up.
        #expect(hit(40, 0) == .ring(1, fraction: 0.25)) // Right.
        #expect(hit(0, 40) == .ring(1, fraction: 0.5))
        #expect(hit(-40, 0) == .ring(1, fraction: 0.75))
        #expect(hit(0, -101) == .outside)
        #expect(SunburstGeometry.hit(x: 1, y: 1, chartRadius: 0, rings: 5) == .outside)
    }

    @Test func `rings grow outwards and fill the chart`() {
        let radii = stride(from: -1.0, through: 5.0, by: 0.1).map(SunburstGeometry.radius)
        #expect(zip(radii, radii.dropFirst()).allSatisfy { $0 <= $1 })
        #expect(abs(SunburstGeometry.radius(5) - 1) < 0.0001)
    }

    @Test func `contents limit long lists`() {
        var tree = FileTree(rootPath: "/r")
        tree.appendChildren((0 ..< 1000).map { item("f\($0)", $0 < 200 ? Int64($0 % 5) : 0) }, to: 0)
        tree.refresh()
        tree.remove([1, 2, 3], released: false)
        let contents = FolderContents(tree: tree, folder: 0)
        let expected = tree.childrenBySize(0)
        #expect(contents.rows == Array(expected.prefix(300)))
        #expect(contents.hiddenCount == expected.count - 300)
        #expect(contents.hiddenSize == expected.dropFirst(300).reduce(0) { $0 + tree.size($1) })
        #expect(FolderContents(tree: tree, folder: 0, showAll: true).rows == expected)
    }

    @Test func `segment lookup matches linear scan`() {
        let layout = SunburstLayout(tree: tree(), root: 0)
        for segment in layout.segments where segment.style != .merged {
            #expect(layout.segment(for: segment.node) == segment)
        }
        #expect(layout.topRingSegments == layout.segments.filter { $0.ring == 1 && $0.style != .merged })
    }
}
