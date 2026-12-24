import DiskKit
import QuickLook
import SwiftUI

/// A finished scan.
struct ResultsView: View {
    let session: ScanSession

    var body: some View {
        if let tree = session.tree {
            Group {
                if !session.searchText.isEmpty {
                    SearchResultsView(session: session, tree: tree)
                } else {
                    switch session.tab {
                    case .browse: BrowseView(session: session)
                    case .largest: LargestView(session: session, tree: tree)
                    case .changes: ChangesView(session: session, tree: tree)
                    case .cleanup: CleanupView(session: session, tree: tree)
                    }
                }
            }
            .safeAreaBar(edge: .bottom) { BasketBar() }
        }
    }
}

/// The chart beside the list of the current folder's contents.
struct BrowseView: View {
    let session: ScanSession

    var body: some View {
        if let snapshot = session.snapshot, let contents = session.contents {
            VStack(spacing: 0) {
                BreadcrumbBar(session: session, tree: snapshot.tree, current: contents.folder)
                HStack(spacing: 0) {
                    chart(snapshot, contents)
                    Divider()
                    ItemList(session: session, snapshot: snapshot, contents: contents)
                        .frame(minWidth: 320, idealWidth: 400, maxWidth: 460)
                }
            }
        } else {
            ProgressView()
        }
    }

    private func chart(_ snapshot: TreeSnapshot, _ contents: FolderContents) -> some View {
        @Bindable var session = session
        return Group {
            if contents.layout.segments.isEmpty {
                ContentUnavailableView("Nothing here takes up space", systemImage: "circle.dashed")
            } else {
                SunburstView(
                    snapshot: snapshot, layout: contents.layout, revision: session.revision,
                    hovered: $session.hovered, canGoUp: session.canGoUp, drag: { session.dragged($0) },
                    onOpen: { session.open($0) }, onSelect: { session.reveal($0) }, onUp: { session.goUp() }
                )
                .frame(maxWidth: 760, maxHeight: 760)
            }
        }
        .padding(26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct BreadcrumbBar: View {
    let session: ScanSession
    let tree: FileTree
    let current: NodeID

    var body: some View {
        let trail = Array(tree.ancestors(current).reversed()) + [current]
        ScrollView(.horizontal) {
            HStack(spacing: 4) {
                ForEach(trail, id: \.self) { node in
                    if node != FileTree.root {
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary)
                    }
                    Button {
                        session.open(node)
                    } label: {
                        Text(node == FileTree.root ? session.name : tree.name(node))
                            .fontWeight(node == current ? .semibold : .regular)
                            .foregroundStyle(node == current ? .primary : .secondary)
                            .lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .frame(maxHeight: .infinity)
        }
        .scrollIndicators(.never)
        // Short trails start at the left; long ones show their end.
        .defaultScrollAnchor(.leading, for: .alignment)
        .defaultScrollAnchor(.trailing, for: .initialOffset)
        .defaultScrollAnchor(.trailing, for: .sizeChanges)
        .frame(height: 34)
        .overlay(alignment: .bottom) { Divider() }
    }
}

struct ItemList: View {
    let session: ScanSession
    let snapshot: TreeSnapshot
    let contents: FolderContents

    @Environment(\.colorScheme) private var colorScheme
    @State private var quickLook: URL?

    private var tree: FileTree {
        snapshot.tree
    }

    var body: some View {
        @Bindable var session = session
        VStack(spacing: 0) {
            header
            ScrollViewReader { scroll in
                List(selection: $session.selection) {
                    ForEach(Array(contents.rows.enumerated()), id: \.element) { index, node in
                        ItemRow(
                            session: session, tree: tree, node: node, share: share(node), color: color(node, index)
                        )
                        .listRowSeparator(.hidden)
                    }
                    if contents.hiddenCount > 0 {
                        Button {
                            session.showsAllRows = true
                        } label: {
                            HStack {
                                Text("Show \(contents.hiddenCount.counted("smaller item"))")
                                Spacer()
                                Text(contents.hiddenSize.formattedSize).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.link)
                        .padding(.vertical, 6)
                    }
                }
                .listStyle(.inset)
                .scrollContentBackground(.hidden)
                .contextMenu(forSelectionType: NodeID.self) { nodes in
                    ItemMenu(session: session, tree: tree, nodes: Array(nodes), quickLook: $quickLook)
                } primaryAction: { nodes in
                    if nodes.count == 1, let node = nodes.first { open(node) }
                }
                .onKeyPress(.space) {
                    guard let node = session.selection.first, tree.kind(node) != .synthetic else { return .ignored }
                    quickLook = quickLook == nil ? URL(filePath: tree.path(node)) : nil
                    return .handled
                }
                .quickLookPreview($quickLook)
                .onChange(of: contents.rows, initial: true) { scrollToSelection(scroll) }
                .onChange(of: session.selection) { scrollToSelection(scroll) }
            }
            .overlay {
                if contents.rows.isEmpty {
                    if tree.flags(contents.folder).contains(.unreadable) {
                        ContentUnavailableView(
                            "Couldn't read this folder", systemImage: "lock",
                            description: Text("There may be more in here than GGEZ System can see.")
                        )
                    } else {
                        ContentUnavailableView("This folder is empty", systemImage: "folder")
                    }
                }
            }
        }
    }

    /// Brings something chosen in the chart into view.
    private func scrollToSelection(_ scroll: ScrollViewProxy) {
        guard session.selection.count == 1, let node = session.selection.first, session.hovered != node else { return }
        withAnimation(.smooth(duration: 0.25)) { scroll.scrollTo(node) }
    }

    private var header: some View {
        let folder = contents.folder
        return HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(folder == FileTree.root ? session.name : tree.name(folder))
                    .font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(tree.itemCount(folder).counted("item")).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Text(tree.size(folder).formattedSize)
                .font(.system(.title3, design: .rounded, weight: .semibold)).monospacedDigit()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    private func open(_ node: NodeID) {
        if tree.isDirectory(node) {
            session.open(node)
        } else if tree.kind(node) != .synthetic {
            quickLook = URL(filePath: tree.path(node))
        }
    }

    private func share(_ node: NodeID) -> Double {
        let largest = contents.rows.first.map(tree.size) ?? 0
        return largest > 0 ? Double(tree.size(node)) / Double(largest) : 0
    }

    /// The same colour as the item's slice, or grey if it's part of "smaller items".
    private func color(_ node: NodeID, _ index: Int) -> Color {
        let palette = Palette(colorScheme)
        if tree.kind(node) == .synthetic { return palette.locked }
        let total = max(1, contents.layout.totalSize)
        guard Double(tree.size(node)) / Double(total) >= SunburstLayout.smallestFraction else { return palette.merged }
        return palette.dot(branch: index)
    }
}

struct ItemRow: View {
    let session: ScanSession
    let tree: FileTree
    let node: NodeID
    let share: Double
    let color: Color

    @State private var showsInfo = false

    var body: some View {
        HStack(spacing: 10) {
            Image(nsImage: ItemIcon.image(for: node, in: tree)).resizable().frame(width: 22, height: 22)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(tree.name(node)).lineLimit(1).truncationMode(.middle)
                    badges
                    Spacer(minLength: 6)
                    if tree.kind(node) != .synthetic {
                        RowBasketButton(session: session, node: node)
                    }
                    Text(tree.shownSize(node)).monospacedDigit().foregroundStyle(.secondary)
                }
                Capsule().fill(color).frame(height: 4)
                    .scaleEffect(x: max(0.012, share), anchor: .leading)
                    .background(.quaternary.opacity(0.5), in: .capsule)
                    .clipShape(.capsule)
            }
        }
        .padding(.vertical, 4)
        .padding(.horizontal, 4)
        .background { RowHoverBackground(session: session, node: node) }
        .contentShape(.rect)
        .onHover { inside in
            if inside { session.hovered = node } else if session.hovered == node { session.hovered = nil }
        }
        .modifier(DragSource(item: tree.kind(node) == .synthetic ? nil : session.dragged(node)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(tree.name(node)), \(tree.shownSize(node))")
    }

    @ViewBuilder private var badges: some View {
        let flags = tree.flags(node)
        if tree.kind(node) == .synthetic {
            if tree.rawName(node) == VolumeScan.unaccountedName {
                Button { showsInfo = true } label: {
                    Image(systemName: "info.circle").font(.caption).foregroundStyle(.secondary)
                }
                .buttonStyle(.plain).help("What this can be")
                .popover(isPresented: $showsInfo) { HiddenSpaceView(session: session) }
            } else {
                info("info.circle", SyntheticInfo.text(for: tree.rawName(node), session: session))
            }
        } else if flags.contains(.mountPoint) {
            info("externaldrive", "Another drive appears here. Scan it separately to see what's on it.")
        } else if flags.contains(.sharedCopy) {
            info("link", sharedText)
        } else if flags.contains(.unreadable) {
            info("lock", "macOS didn't allow this folder to be read, so its size isn't known.")
        } else if flags.contains(.dataless) {
            info("icloud", "This is in iCloud and not downloaded, so it uses almost no space here.")
        }
    }

    private var sharedText: String {
        guard let owner = tree.countedCopy(of: node) else { return "Shares its storage with another file." }
        return "Shares its storage with another file, which is where the space is counted: "
            + PathMapper.system.finderPath(tree.path(owner))
    }

    private func info(_ symbol: String, _ text: String) -> some View {
        Button { showsInfo = true } label: {
            Image(systemName: symbol).font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help(text)
        .popover(isPresented: $showsInfo) { Text(text).frame(width: 280, alignment: .leading).padding(14) }
    }
}

/// Isolates hover observation so moving the pointer doesn't re-render every row's body.
private struct RowHoverBackground: View {
    let session: ScanSession
    let node: NodeID

    var body: some View {
        if session.hovered == node {
            RoundedRectangle(cornerRadius: 7).fill(.primary.opacity(0.06))
        }
    }
}

/// Isolates hover and selection observation for the row's Basket button.
private struct RowBasketButton: View {
    let session: ScanSession
    let node: NodeID

    var body: some View {
        BasketButton(
            session: session,
            node: node,
            isVisible: session.hovered == node || session.selection == [node]
        )
    }
}

/// Lets an item be dragged to the Basket. Things like "macOS" can't be.
struct DragSource: ViewModifier {
    let item: DraggedItem?

    func body(content: Content) -> some View {
        if let item { content.draggable(item) } else { content }
    }
}

extension ScanSession {
    func dragged(_ node: NodeID) -> DraggedItem? {
        snapshot.map { DraggedItem(node: node, target: target, scan: $0.scan) }
    }
}

extension FileTree {
    /// A dash when the size isn't known, rather than a misleading zero.
    func shownSize(_ node: NodeID) -> String {
        let unknown = flags(node).contains(.unreadable) || flags(node).contains(.mountPoint)
        return size(node) == 0 && unknown ? "—" : size(node).formattedSize
    }
}

enum SyntheticInfo {
    static func text(for name: String, session: ScanSession) -> String {
        if name == VolumeScan.systemName {
            return "The macOS system itself, which is locked and can't be made smaller."
        }
        var text = "Space in use that isn't in any file GGEZ System could see. It can be snapshots "
            + "(kept by Time Machine or macOS updates), file-system overhead, folders that couldn't be "
            + "read, or things moved to the Trash since the scan."
        let system = session.unreadableCount - session.privateCount - session.failedCount
        if session.privateCount > 0 {
            text += " In this scan, macOS kept \(session.privateCount.counted("folder")) private."
        }
        if system > 0 {
            text += " \(system.counted("folder")) can only be read by the system or another account, which is normal."
        }
        return text
    }
}

/// The right-click menu for items, shared by every list.
struct ItemMenu: View {
    let session: ScanSession
    let tree: FileTree
    let nodes: [NodeID]
    @Binding var quickLook: URL?
    var isCollectable = true
    @Environment(AppModel.self) private var model

    var body: some View {
        let real = nodes.filter { tree.kind($0) != .synthetic }
        if let node = real.first {
            if isCollectable {
                if real.allSatisfy({ model.basket.contains($0, in: session) }) {
                    Button("Remove from Basket", systemImage: "basket") {
                        for item in real {
                            model.basket.toggle(item, from: session)
                        }
                    }
                } else {
                    Button("Add to Basket", systemImage: "basket") { model.basket.add(real, from: session) }
                }
                Divider()
            }
            if real.count == 1 {
                if tree.isDirectory(node) {
                    Button("Open", systemImage: "arrow.down.right.circle") {
                        session.tab = .browse
                        session.searchText = ""
                        session.open(node)
                    }
                }
                Button("Quick Look", systemImage: "eye") { quickLook = URL(filePath: tree.path(node)) }
            }
            Button("Show in Finder", systemImage: "finder") {
                NSWorkspace.shared.activateFileViewerSelecting(real.map { URL(filePath: tree.path($0)) })
            }
            Button("Copy Path", systemImage: "doc.on.doc") {
                NSPasteboard.general.clearContents()
                let paths = real.map { PathMapper.system.finderPath(tree.path($0)) }
                NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
            }
            if real.count == 1, tree.isDirectory(node) {
                Divider()
                Button("Rescan This Folder", systemImage: "arrow.clockwise") { session.rescan(node) }
            }
        }
    }
}
