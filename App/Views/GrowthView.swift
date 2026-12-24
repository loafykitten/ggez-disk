import Charts
import DiskKit
import SwiftUI

/// What keeps coming back or growing, over all saved scans.
struct GrowthView: View {
    private struct LoadKey: Hashable {
        var baseline: UUID?
        var revision: Int
    }

    let session: ScanSession
    let tree: FileTree

    var body: some View {
        Group {
            if let growth = session.changes.growth {
                if growth.scans < GrowthHistory.fewestScans {
                    message(
                        "Not enough scans yet", "chart.line.uptrend.xyaxis",
                        "It takes at least \(GrowthHistory.fewestScans) scans on different days to see a pattern. "
                            + "There \(growth.scans == 1 ? "is 1" : "are \(growth.scans)") so far."
                    )
                } else if growth.items.isEmpty {
                    message(
                        "Nothing stands out", "checkmark.circle",
                        "In \(growth.scans) scans, nothing over \(GrowthHistory.smallestAmount.formattedSize) kept "
                            + "growing or came back after it was cleared."
                    )
                } else {
                    ItemTable(session: session, tree: tree) {
                        let back = growth.items.filter { if case .comesBack = $0.pattern { true } else { false } }
                        let growing = growth.items.filter { $0.pattern == .keepsGrowing }
                        section("Comes back after it's cleared", back)
                        section("Keeps growing", growing)
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: LoadKey(baseline: session.changes.result?.baseline.id, revision: session.revision)) {
            await session.changes.loadGrowth()
        }
    }

    private func message(_ title: String, _ symbol: String, _ text: String) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(text)).frame(
            maxWidth: .infinity,
            maxHeight: .infinity
        )
    }

    @ViewBuilder private func section(_ title: String, _ items: [GrowthHistory.Item]) -> some View {
        if !items.isEmpty {
            Section(title) {
                ForEach(items) { item in
                    let path = (tree.rootPath == "/" ? "" : tree.rootPath) + "/" + item.path.joined(separator: "/")
                    // Something else can be in its place by now.
                    let node = tree.node(at: path).flatMap { tree.isDirectory($0) == item.isFolder ? $0 : nil }
                    GrowthRow(session: session, tree: tree, item: item, node: node).tag(node ?? .max)
                        .selectionDisabled(node == nil)
                }
            }
        }
    }
}

private struct GrowthRow: View {
    let session: ScanSession
    let tree: FileTree
    let item: GrowthHistory.Item
    let node: NodeID?
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 12) {
            icon.resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.path.last?.replacing(":", with: "/") ?? "").lineLimit(1).truncationMode(.middle)
                Text(location).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 8)
            SizeLine(points: item.points).frame(width: 150, height: 34)
            ZStack { if let node { SelectableBasketButton(session: session, node: node, isHovering: isHovering) } }
                .frame(width: 20)
            VStack(alignment: .trailing, spacing: 2) {
                Text("+" + item.amount.formattedSize).fontWeight(.medium).monospacedDigit()
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            .frame(width: 170, alignment: .trailing)
        }
        .padding(.vertical, 5)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .modifier(DragSource(item: node.flatMap(session.dragged)))
        .accessibilityElement(children: .combine)
    }

    private var icon: Image {
        if let node { return Image(nsImage: ItemIcon.image(for: node, in: tree)) }
        return Image(nsImage: ItemIcon.generic(named: item.path.last ?? "", isFolder: item.isFolder))
    }

    private var location: String {
        ([session.name] + item.path.dropLast().map { $0.replacing(":", with: "/") }).joined(separator: " › ")
    }

    private var detail: String {
        switch item.pattern {
        case let .comesBack(times, days):
            let time = days < 1 ? "in under a day" : "in \(Int(days.rounded(.up)).counted("day"))"
            return times == 1 ? "came back once, \(time)" : "came back \(times) times, once \(time)"
        case .keepsGrowing:
            return "over \(item.points.count) scans"
        }
    }
}

/// Every measurement, because a summary alone would have to be believed.
private struct SizeLine: View {
    let points: [GrowthHistory.Point]
    @State private var picked: Date?

    var body: some View {
        let known = points.compactMap { point in point.size.map { (date: point.date, size: $0) } }
        let near = picked
            .flatMap { date in
                known.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) }
            }
        Chart {
            ForEach(known, id: \.date) { point in
                LineMark(x: .value("Date", point.date), y: .value("Size", point.size)).foregroundStyle(.tint)
                    .lineStyle(StrokeStyle(lineWidth: 1.5))
                PointMark(x: .value("Date", point.date), y: .value("Size", point.size)).foregroundStyle(.tint)
                    .symbolSize(near?.date == point.date ? 40 : 10)
            }
        }
        .chartXAxis(.hidden).chartYAxis(.hidden)
        .chartYScale(domain: .automatic(includesZero: true))
        .chartHover($picked)
        .overlay(alignment: .top) {
            if let near {
                Text("\(near.date.formatted(.dateTime.day().month(.abbreviated))): \(near.size.formattedSize)")
                    .font(.caption2).padding(.horizontal, 5).padding(.vertical, 1).background(.background, in: .capsule)
                    .offset(y: -10).fixedSize()
            }
        }
        .accessibilityLabel(known
            .map { "\($0.date.formatted(date: .abbreviated, time: .omitted)) \($0.size.formattedSize)" }
            .joined(separator: ", "))
    }
}
