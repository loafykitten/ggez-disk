import Observation
import ProcessKit
import SwiftUI
import SystemKit

@Observable
final class AppsModel {
    enum Order: String, CaseIterable, Identifiable {
        case name = "Name", size = "Size", changed = "Changed"
        var id: Self {
            self
        }
    }

    private(set) var apps: [InstalledApp]? {
        didSet {
            appsByID = Dictionary((apps ?? []).map { ($0.id, $0) }) { first, _ in first }
            updateShown()
        }
    }

    private(set) var sizes: [String: FolderSize] = [:] {
        didSet { if order == .size { updateShown() } }
    }

    private(set) var related: [String: [RelatedItem]] = [:]
    private(set) var intel: [IntelItem]? {
        didSet { updateIntelIndex() }
    }

    private(set) var shown: [InstalledApp] = []
    private(set) var looseIntel: [IntelItem] = []
    private(set) var isLoading = false
    /// Goes up with every look, so an earlier one can't write into a later one.
    private(set) var loads = 0
    var selection: String?
    var order = Order.size {
        didSet { if order != oldValue { updateShown() } }
    }

    var filter = "" {
        didSet { if filter != oldValue { updateShown() } }
    }

    var showsIntelOnly = false {
        didSet { if showsIntelOnly != oldValue { updateShown() } }
    }

    @ObservationIgnored private var appsByID: [String: InstalledApp] = [:]
    @ObservationIgnored private var intelPartsByApp: [String: [IntelItem]] = [:]
    @ObservationIgnored private unowned let system: SystemModel

    init(system: SystemModel) {
        self.system = system
    }

    var selectedApp: InstalledApp? {
        selection.flatMap { appsByID[$0] }
    }

    func load(again: Bool = false) async {
        loads += 1
        let number = loads
        isLoading = true
        defer { if number == loads { isLoading = false } }
        let found = await system.source.apps()
        guard !Task.isCancelled, number == loads else { return }
        // An app that was updated is another app, as far as sizes and parts go.
        let known = Set(apps ?? [])
        var nextSizes = sizes
        var resetIntel = false
        for app in found where again || !known.contains(app) {
            nextSizes[app.path] = nil
            related[app.path] = nil
            resetIntel = true
        }
        if resetIntel { intel = nil }
        sizes = nextSizes
        apps = found
        if selection == nil || !found.contains(where: { $0.id == selection }) { selection = found.first?.id }
        // Big apps have hundreds of thousands of files. A few at a time keeps the Mac usable.
        let source = system.source
        await withTaskGroup(of: (String, FolderSize).self) { group in
            var waiting = found.filter { sizes[$0.path] == nil }.makeIterator()
            for _ in 0 ..< 4 {
                if let app = waiting.next() { group.addTask { await (app.path, source.size(of: app.path)) } }
            }
            for await (path, size) in group {
                if Task.isCancelled || number != loads { return }
                sizes[path] = size
                if let app = waiting.next() { group.addTask { await (app.path, source.size(of: app.path)) } }
            }
        }
        if intel == nil, !Task.isCancelled, number == loads {
            let items = await source.intelItems(in: found)
            if !Task.isCancelled, number == loads { intel = items }
        }
    }

    func loadRelated(_ app: InstalledApp) async {
        guard related[app.path] == nil else { return }
        let number = loads
        let items = await system.source.related(to: app)
        // After a refresh, what was found before it is out of date.
        if !Task.isCancelled, number == loads { related[app.path] = items }
    }

    func intelParts(of app: InstalledApp) -> [IntelItem] {
        intelPartsByApp[app.path] ?? []
    }

    private func updateIntelIndex() {
        var parts: [String: [IntelItem]] = [:]
        var loose: [IntelItem] = []
        for item in intel ?? [] {
            switch item.kind {
            case let .part(app): parts[app, default: []].append(item)
            case .plugin, .tool: loose.append(item)
            case .app: break
            }
        }
        intelPartsByApp = parts
        looseIntel = loose
        if showsIntelOnly { updateShown() }
    }

    private func updateShown() {
        let filtered = (apps ?? []).filter { app in
            (filter.isEmpty || app.name.localizedCaseInsensitiveContains(filter))
                && (!showsIntelOnly || app.architectures.isIntelOnly || intelPartsByApp[app.path] != nil)
        }
        shown = switch order {
        case .name: filtered
        case .size: filtered
            .sorted { (sizes[$0.path]?.allocated ?? 0, $1.name) > (sizes[$1.path]?.allocated ?? 0, $0.name) }
        case .changed: filtered.sorted { ($0.changed ?? .distantPast) > ($1.changed ?? .distantPast) }
        }
    }
}

struct AppsView: View {
    @Bindable var state: AppsModel

    init(model: AppsModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(
                tool: .apps,
                note: "macOS 28 drops support for most Intel apps. Nothing can be removed from here."
            ) {
                RefreshButton(isLoading: state.isLoading) { Task { await state.load(again: true) } }
            }
            Divider()
            if state.apps == nil {
                Loading()
            } else {
                // Not a split view: that moves its divider whenever the right side changes.
                HStack(spacing: 0) {
                    list.frame(width: 340)
                    Divider()
                    detail.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .task { await state.load() }
    }

    private var list: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Filter", text: $state.filter).textFieldStyle(.roundedBorder)
                Picker("Sort by", selection: $state.order) {
                    ForEach(AppsModel.Order.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().fixedSize()
                Toggle("Intel", isOn: $state.showsIntelOnly).toggleStyle(.button)
                    .help("Only apps that are made for Intel, or have parts that are")
            }
            .padding(10)
            Divider()
            if state.shown.isEmpty {
                EmptyResult(
                    title: "No apps", symbol: "square.grid.2x2",
                    text: !state.filter.isEmpty ? "Nothing matches." : state.intel == nil
                        ? "Still looking inside your apps…" : "All your apps run natively."
                )
            } else {
                List(state.shown, selection: $state.selection) { AppRow(app: $0, size: state.sizes[$0.path]).tag($0.id)
                }
            }
            if !state.looseIntel.isEmpty { LooseIntel(items: state.looseIntel) }
        }
    }

    @ViewBuilder private var detail: some View {
        if let app = state.selectedApp {
            AppDetail(model: state, app: app).id(app.id)
        } else {
            EmptyResult(title: "Choose an app", symbol: "square.grid.2x2", text: "")
        }
    }
}

/// Says so when a part couldn't be measured.
private func shownSize(_ size: Int64, isIncomplete: Bool) -> String {
    isIncomplete ? "at least " + size.formattedSize : size.formattedSize
}

private extension FolderSize {
    var shown: String {
        shownSize(allocated, isIncomplete: unreadable > 0)
    }
}

private struct AppRow: View {
    let app: InstalledApp
    let size: FolderSize?

    var body: some View {
        HStack(spacing: 10) {
            IconView(path: app.path, size: 28)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).lineLimit(1)
                Text(app.version.isEmpty ? "No version" : app.version).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if app.architectures.isIntelOnly { Tag(text: "Intel", symbol: "cpu", tint: .orange) }
            if let size {
                Text(size.shown).foregroundStyle(.secondary).monospacedDigit()
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        .padding(.vertical, 2)
        .contextMenu { PathMenu(path: app.path) }
    }
}

/// Plug-ins and tools outside of apps.
private struct LooseIntel: View {
    let items: [IntelItem]
    @State private var isShown = false

    var body: some View {
        Divider()
        Button { isShown = true } label: {
            Label(
                "\(items.count.counted("Intel plug-in or tool", "Intel plug-ins and tools")) outside of apps",
                systemImage: "puzzlepiece.extension"
            )
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(.rect)
        }
        .buttonStyle(.plain).padding(10)
        .popover(isPresented: $isShown) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Made for Intel only").font(.headline)
                Text("Look for newer versions of these before you update to macOS 28.").foregroundStyle(.secondary)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(items) { item in
                            HStack {
                                PathText(path: item.path)
                                Spacer(minLength: 8)
                                Button("Show") { showInFinder(item.path) }.controlSize(.small)
                            }
                        }
                    }
                }
                .frame(maxHeight: 260)
            }
            .padding(16).frame(width: 460)
        }
    }
}

private struct AppDetail: View {
    let model: AppsModel
    let app: InstalledApp

    var body: some View {
        let related = model.related[app.path], size = model.sizes[app.path]
        let own = (related ?? []).filter { $0.evidence == .certain }
        let certain = shownSize(own.reduce(0) { $0 + $1.size }, isIncomplete: own.contains(where: \.isIncomplete))
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    IconView(path: app.path, size: 56)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.name).font(.title2.weight(.semibold))
                        Text(app.version.isEmpty ? "No version" : "Version \(app.version)").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Show in Finder") { showInFinder(app.path) }.fixedSize()
                }
                HStack(spacing: 12) {
                    StatTile(title: "App", value: size?.shown ?? "…")
                    StatTile(
                        title: "Its own data",
                        value: related == nil ? "…" : certain,
                        detail: "Certain matches only"
                    )
                }
                compatibility
                if let related {
                    section("Certainly this app's", related.filter { $0.evidence == .certain })
                    section("Probably this app's", related.filter { $0.evidence == .likely })
                    section("Shared with other apps", related.filter { $0.evidence == .shared })
                    if related.isEmpty { Text("It keeps nothing in the usual places.").foregroundStyle(.secondary) }
                } else {
                    HStack {
                        ProgressView().controlSize(.small); Text("Looking for its files…").foregroundStyle(.secondary)
                    }
                }
            }
            .padding(20)
        }
        .task(id: related == nil ? model.loads : -1) { await model.loadRelated(app) }
    }

    @ViewBuilder private var compatibility: some View {
        let parts = model.intelParts(of: app)
        if app.architectures.isIntelOnly {
            Label(
                "Made for Intel only. It won't open on macOS 28 without an update from its developer.",
                systemImage: "cpu"
            ).foregroundStyle(.orange)
        } else if !parts.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    "Runs natively, but \(parts.count.counted("part")) inside can only run on Intel. "
                        + "Something in it may stop working on macOS 28.",
                    systemImage: "cpu"
                )
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                ForEach(parts.prefix(5)) {
                    PathText(path: String($0.path.dropFirst(app.path.count + 1))).font(.callout)
                        .foregroundStyle(.secondary)
                }
                if parts.count > 5 { Text("and \(parts.count - 5) more").font(.callout).foregroundStyle(.secondary) }
            }
        } else if app.architectures.contains(.appleSilicon) {
            Label(
                model.intel == nil ? "Runs natively. Still checking its parts…" : "Runs natively, with all its parts.",
                systemImage: "checkmark.circle"
            ).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func section(_ title: String, _ items: [RelatedItem]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline)
                ForEach(items) { item in
                    HStack(spacing: 10) {
                        IconView(path: item.path, size: 18)
                        PathText(path: item.path)
                        Spacer(minLength: 8)
                        Text(shownSize(item.size, isIncomplete: item.isIncomplete)).monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout).help(item.reason).contextMenu { PathMenu(path: item.path) }
                }
            }
        }
    }
}
