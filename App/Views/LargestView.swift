import DiskKit
import SwiftUI

/// The biggest folders or files in the whole scan, wherever they are.
struct LargestView: View {
    let session: ScanSession
    let tree: FileTree
    @State private var expanded: Set<NodeID> = []

    private struct Row: Identifiable {
        var node: NodeID
        var isChild: Bool
        var parent: NodeID?
        var id: String {
            "\(parent.map(String.init) ?? "")/\(node)"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            filters
            Divider()
            if let nodes = session.largest {
                if nodes.isEmpty {
                    ContentUnavailableView(
                        "Nothing matches", systemImage: "line.3.horizontal.decrease",
                        description: Text("Try a smaller size or a different filter.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    list(nodes)
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: session.revision) { expanded = [] }
    }

    private func list(_ nodes: [NodeID]) -> some View {
        ItemTable(session: session, tree: tree) {
            ForEach(rows(nodes)) { row in
                HStack(spacing: 4) {
                    disclosure(row)
                    FlatItemRow(session: session, tree: tree, node: row.node, showsLocation: !row.isChild)
                }
                .padding(.leading, row.isChild ? 26 : 0)
                .tag(row.node)
                .listRowSeparator(row.isChild ? .hidden : .automatic)
            }
        }
    }

    private func rows(_ nodes: [NodeID]) -> [Row] {
        nodes.flatMap { node in
            var rows = [Row(node: node, isChild: false)]
            if expanded.contains(node) {
                rows += tree.biggestChildren(node, limit: 6).map { Row(node: $0, isChild: true, parent: node) }
            }
            return rows
        }
    }

    @ViewBuilder private func disclosure(_ row: Row) -> some View {
        if !row.isChild, tree.isDirectory(row.node), !tree.isPackage(row.node) {
            let isOpen = expanded.contains(row.node)
            Button {
                withAnimation(.smooth(duration: 0.2)) {
                    if isOpen { expanded.remove(row.node) } else { expanded.insert(row.node) }
                }
            } label: {
                Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isOpen ? 90 : 0)).frame(width: 18, height: 24).contentShape(.rect)
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .accessibilityLabel(isOpen ? "Hide contents" : "Show the biggest things inside")
        } else {
            Color.clear.frame(width: 18, height: 1)
        }
    }

    private var filters: some View {
        @Bindable var session = session
        return HStack(spacing: 10) {
            Picker("Show", selection: $session.largestQuery.subject) {
                ForEach(LargestQuery.Subject.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Spacer()
            if session.largestQuery.subject == .files {
                Picker("Type", selection: $session.largestQuery.category) {
                    Text("Any type").tag(FileCategory?.none)
                    Divider()
                    ForEach(FileCategory.allCases) { Text($0.rawValue).tag(FileCategory?.some($0)) }
                }
                .labelsHidden().fixedSize()
            } else {
                Toggle("Show all folders", isOn: $session.largestQuery.includesWrappers)
                    .help("Also list folders that mostly just hold one bigger folder")
            }
            Picker("Size", selection: $session.largestQuery.minimumSize) {
                Text("Any size").tag(Int64(0))
                ForEach([100, 500, 1000, 5000, 10000], id: \.self) { megabytes in
                    Text("Over \((Int64(megabytes) * 1_000_000).formattedSize)").tag(Int64(megabytes) * 1_000_000)
                }
            }
            .labelsHidden().fixedSize()
            Picker("Changed", selection: age) {
                Text("Any time").tag(Age.any)
                ForEach([Age.sixMonths, .oneYear, .twoYears], id: \.self) { Text($0.title).tag($0) }
            }
            .labelsHidden().frame(minWidth: 110, maxWidth: 200)
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
    }

    private enum Age: Int {
        case any = 0, sixMonths = 6, oneYear = 12, twoYears = 24

        var title: String {
            switch self {
            case .any: "Any time"
            case .sixMonths: "Not modified in 6 months"
            case .oneYear: "Not modified in a year"
            case .twoYears: "Not modified in 2 years"
            }
        }
    }

    private var age: Binding<Age> {
        Binding {
            guard let date = session.largestQuery.unmodifiedSince else { return .any }
            let months = Calendar.current.dateComponents([.month], from: date, to: .now.addingTimeInterval(3600))
                .month ?? 0
            return Age(rawValue: months) ?? .any
        } set: { age in
            session.largestQuery.unmodifiedSince = age == .any
                ? nil : Calendar.current.date(byAdding: .month, value: -age.rawValue, to: .now)
        }
    }
}

/// A list of items from anywhere in the scan, with the shared menu, Quick Look and double-click.
struct ItemTable<Rows: View>: View {
    let session: ScanSession
    let tree: FileTree
    @ViewBuilder var rows: Rows
    @State private var quickLook: URL?

    var body: some View {
        @Bindable var session = session
        List(selection: $session.selection) { rows }
            .listStyle(.inset)
            .scrollContentBackground(.hidden)
            .contextMenu(forSelectionType: NodeID.self) { nodes in
                ItemMenu(session: session, tree: tree, nodes: Array(nodes), quickLook: $quickLook)
            } primaryAction: { nodes in
                guard nodes.count == 1, let node = nodes.first else { return }
                if tree.isDirectory(node), !tree.isPackage(node) {
                    session.tab = .browse
                    session.searchText = ""
                    session.open(node)
                } else {
                    session.reveal(node)
                }
            }
            .onKeyPress(.space) {
                guard let node = session.selection.first, tree.kind(node) != .synthetic else { return .ignored }
                quickLook = quickLook == nil ? URL(filePath: tree.path(node)) : nil
                return .handled
            }
            .quickLookPreview($quickLook)
    }
}

/// One item with where it is, for lists that aren't inside a single folder.
struct FlatItemRow: View {
    let session: ScanSession
    let tree: FileTree
    let node: NodeID
    var showsLocation = true
    /// Off for things that are handled somewhere else and mustn't be collected.
    var isCollectable = true
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: ItemIcon.image(for: node, in: tree)).resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 2) {
                Text(tree.name(node)).lineLimit(1).truncationMode(.middle)
                if showsLocation {
                    Text(location).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 12)
            if isCollectable {
                SelectableBasketButton(session: session, node: node, isHovering: isHovering)
            }
            if let date = tree.lastModified(node) {
                Text(date, format: .dateTime.year().month(.abbreviated))
                    .font(.callout).foregroundStyle(.secondary).frame(width: 80, alignment: .trailing)
                    .help("Last modified \(date.formatted(date: .long, time: .shortened))")
            }
            VStack(alignment: .trailing, spacing: 2) {
                Text(tree.shownSize(node)).monospacedDigit()
                Text(formattedShare(tree.size(node), of: tree.size(FileTree.root)))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(width: 82, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .modifier(DragSource(item: isCollectable ? session.dragged(node) : nil))
        .accessibilityElement(children: .combine)
    }

    private var location: String {
        let names = tree.ancestors(node).reversed().map { $0 == FileTree.root ? session.name : tree.name($0) }
        return names.joined(separator: " › ")
    }
}

/// Isolates selection observation so clicking a row doesn't re-render every visible row.
struct SelectableBasketButton: View {
    let session: ScanSession
    let node: NodeID
    var isHovering: Bool

    var body: some View {
        BasketButton(session: session, node: node, isVisible: isHovering || session.selection == [node])
    }
}

/// Adds to the Basket, or takes out again. Always shown for items that are in it.
struct BasketButton: View {
    @Environment(AppModel.self) private var model
    @Environment(\.backgroundProminence) private var prominence
    let session: ScanSession
    let node: NodeID
    var isVisible: Bool

    var body: some View {
        let isIn = model.basket.contains(node, in: session)
        Button(
            isIn ? "Remove from Basket" : "Add to Basket",
            systemImage: isIn ? "checkmark.circle.fill" : "plus.circle"
        ) {
            model.basket.toggle(node, from: session)
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.title3)
        .foregroundStyle(isIn && prominence != .increased ? AnyShapeStyle(.tint) :
            AnyShapeStyle(.primary.opacity(isIn ? 1 : 0.55)))
        .opacity(isIn || isVisible ? 1 : 0)
        .help(isIn ? "Remove from Basket" : "Add to Basket")
    }
}

struct SearchResultsView: View {
    let session: ScanSession
    let tree: FileTree

    var body: some View {
        if let result = session.searchResult {
            if result.nodes.isEmpty {
                ContentUnavailableView.search(text: session.searchText)
            } else {
                VStack(spacing: 0) {
                    Text(summary(result)).font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 18).padding(.vertical, 10)
                    Divider()
                    ItemTable(session: session, tree: tree) {
                        ForEach(result.nodes, id: \.self) { node in
                            FlatItemRow(session: session, tree: tree, node: node).tag(node)
                        }
                    }
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func summary(_ result: SearchResult) -> String {
        let count = result.matchCount.counted("match", "matches")
        return result.nodes.count < result.matchCount
            ? "\(count). Showing the \(result.nodes.count.formatted()) biggest." : count + ", biggest first"
    }
}
