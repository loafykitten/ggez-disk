import Observation
import SwiftUI
import SystemKit

@Observable
final class PermissionsModel {
    enum Grouping: String, CaseIterable, Identifiable {
        case app = "By App", permission = "By Permission"
        var id: Self {
            self
        }
    }

    /// An app or tool that asked for something.
    nonisolated struct Client: Identifiable, Hashable {
        var id: String
        var name: String
        var path: String?
        /// Nothing with this ID is installed any more.
        var isGone: Bool
        /// A place to take the icon from. Command-line tools have none of their own.
        var icon: String {
            guard let path else { return ".app" }
            return path.contains(".app") ? path : ""
        }
    }

    struct Entry: Identifiable {
        var client: Client
        var grant: PermissionGrant
        var service: Permissions.Service
        var id: String {
            grant.id
        }
    }

    struct Group: Identifiable {
        var id: String
        var client: Client?
        var service: Permissions.Service?
        var entries: [Entry]
        var powerful: Int
    }

    private(set) var entries: [Entry]? {
        didSet { regroup() }
    }

    private(set) var problem: Permissions.Problem?
    private(set) var isLoading = false
    private(set) var groups: [Group] = []
    private(set) var hasShownEntries = false
    var grouping = Grouping.app {
        didSet { if grouping != oldValue { regroup() } }
    }

    var showsDenied = false {
        didSet { if showsDenied != oldValue { regroup() } }
    }

    var showsApple = false {
        didSet { if showsApple != oldValue { regroup() } }
    }

    @ObservationIgnored private unowned let system: SystemModel

    init(system: SystemModel) {
        self.system = system
    }

    @ObservationIgnored private var latest = 0

    /// Access can be given while an earlier look is still going on. The last one counts.
    func load() async {
        latest += 1
        let number = latest
        isLoading = true
        defer { if number == latest { isLoading = false } }
        let answer = await system.source.permissions()
        guard number == latest else { return }
        switch answer {
        case let .success(grants):
            problem = nil
            let isDemo = system.source is DemoSource
            let clients = await inBackground { _ in
                // An app with many permissions is looked up once.
                Dictionary(grouping: grants, by: \.client).compactMapValues { $0.first.map { Self.client(
                    $0,
                    isDemo: isDemo
                ) } }
            }
            guard number == latest else { return }
            entries = grants.compactMap { grant in
                clients[grant.client]
                    .map { Entry(client: $0, grant: grant, service: Permissions.service(grant.service)) }
            }
        case let .failure(problem):
            self.problem = problem
            entries = nil
        }
    }

    static func farReaching(_ entries: [Entry]) -> Int {
        Set(entries.filter { $0.service.isPowerful && $0.grant.answer != .denied }.map(\.service)).count
    }

    private nonisolated static func client(_ grant: PermissionGrant, isDemo: Bool) -> Client {
        if grant.isPath {
            return Client(
                id: grant.client, name: (grant.client as NSString).lastPathComponent, path: grant.client,
                isGone: !isDemo && !FileManager.default.fileExists(atPath: grant.client)
            )
        }
        if isDemo {
            return Client(
                id: grant.client,
                name: DemoSource.name(of: grant.client),
                path: nil,
                isGone: grant.client == "com.example.oldrecorder"
            )
        }
        let url = (LSCopyApplicationURLsForBundleIdentifier(grant.client as CFString, nil)?
            .takeRetainedValue() as? [URL])?.first
        let path = url?.path(percentEncoded: false)
        return Client(
            id: grant.client,
            name: path.map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension } ?? grant
                .client,
            // Parts of macOS and of apps have IDs too, but can't be looked up like apps.
            path: path, isGone: path == nil && !grant.client.hasPrefix("com.apple.")
        )
    }

    private func regroup() {
        let shown = (entries ?? []).filter { entry in
            (showsDenied || entry.grant.answer != .denied) && (showsApple || !entry.client.id.hasPrefix("com.apple."))
        }
        hasShownEntries = !shown.isEmpty
        switch grouping {
        case .app:
            groups = Dictionary(grouping: shown, by: \.client).map { client, items in
                let sorted = items.sorted { ($0.service.isPowerful ? 0 : 1, $0.service.name) < (
                    $1.service.isPowerful ? 0 : 1,
                    $1.service.name
                ) }
                return Group(
                    id: client.id, client: client, service: nil, entries: sorted,
                    powerful: Self.farReaching(sorted)
                )
            }
            .sorted { left, right in
                left.powerful != right.powerful
                    ? left.powerful > right.powerful
                    : (left.client?.name ?? "") < (right.client?.name ?? "")
            }
        case .permission:
            groups = Dictionary(grouping: shown, by: \.service).map { service, items in
                Group(
                    id: service.name, client: nil, service: service,
                    entries: items.sorted {
                        $0.client.name.localizedStandardCompare($1.client.name) == .orderedAscending
                    },
                    powerful: 0
                )
            }
            .sorted { ($0.service?.isPowerful == true ? 0 : 1, $0.id) < ($1.service?.isPowerful == true ? 0 : 1, $1.id)
            }
        }
    }
}

struct PermissionsView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: PermissionsModel

    init(model: PermissionsModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(tool: .permissions, note: "What you allowed, and when. Changes are made in System Settings.") {
                RefreshButton(isLoading: state.isLoading) { Task { await state.load() } }
            }
            HStack {
                Picker("Group", selection: $state.grouping) {
                    ForEach(PermissionsModel.Grouping.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                Toggle("Denied too", isOn: $state.showsDenied).toggleStyle(.checkbox)
                Toggle("Apple's too", isOn: $state.showsApple).toggleStyle(.checkbox)
            }
            .padding(.horizontal, 20).padding(.bottom, 12)
            Divider()
            content
        }
        // Access may have been given while the app was in the background.
        .task(id: model.access) { await state.load() }
    }

    @ViewBuilder private var content: some View {
        if state.problem == .noAccess {
            ContentUnavailableView {
                Label("macOS keeps this list private", systemImage: "lock")
            } description: {
                Text("With Full Disk Access, GGEZ System can read it.")
            } actions: {
                Button("Give Access…") { model.showsAccessGuide = true }.buttonStyle(.glassProminent)
            }
        } else if state.problem == .unknownFormat {
            EmptyResult(
                title: "This version of macOS keeps the list differently", symbol: "questionmark.circle",
                text: "Rather than show something wrong, GGEZ System shows nothing. System Settings has the full list."
            )
        } else if state.entries == nil {
            Loading()
        } else if !state.hasShownEntries {
            EmptyResult(
                title: "Nothing to show",
                symbol: "checkmark.shield",
                text: "No app has been allowed anything special."
            )
        } else {
            List {
                ForEach(state.groups) { group in
                    Section {
                        ForEach(group.entries) { PermissionRow(entry: $0, showsApp: state.grouping == .permission) }
                    } header: {
                        if let client = group.client {
                            ClientHeader(client: client, powerful: group.powerful)
                        }
                        if let service = group
                            .service { Label(service.name, systemImage: service.symbol).font(.headline) }
                    }
                }
            }
        }
    }
}

private struct ClientHeader: View {
    let client: PermissionsModel.Client
    let powerful: Int

    var body: some View {
        HStack(spacing: 8) {
            IconView(path: client.icon, size: 20)
            Text(client.name).font(.headline).foregroundStyle(.primary).lineLimit(1).layoutPriority(1)
            if powerful > 0 {
                Tag(text: "\(powerful.formatted()) far-reaching")
                    .help("Permissions that let it see or control a lot, such as the screen or all files")
            }
            if client.isGone { Tag(text: "Not found on this Mac", symbol: "questionmark", tint: .orange) }
        }
        .padding(.vertical, 2)
    }
}

private struct PermissionRow: View {
    let entry: PermissionsModel.Entry
    let showsApp: Bool

    var body: some View {
        HStack(spacing: 12) {
            if showsApp {
                IconView(path: entry.client.icon, size: 22)
                Text(entry.client.name).lineLimit(1)
                if entry.client.isGone { Tag(text: "Not found on this Mac", symbol: "questionmark", tint: .orange) }
            } else {
                Image(systemName: entry.service.symbol).foregroundStyle(.secondary).frame(width: 22)
                Text(entry.service.name)
                if let target = entry.grant
                    .target { Text(target).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle) }
            }
            Spacer(minLength: 8)
            if entry.grant.answer == .denied { Tag(text: "Denied", symbol: "nosign") }
            if entry.grant.answer == .limited { Tag(text: "Limited") }
            if let changed = entry.grant.changed {
                Text("since \(changed.formatted(date: .abbreviated, time: .omitted))").font(.callout)
                    .foregroundStyle(.secondary)
            }
            if let page = entry.service.page {
                Button("Change…") {
                    let link = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?" + page
                    if let url = URL(string: link) { NSWorkspace.shared.open(url) }
                }
                .controlSize(.small)
            }
        }
        .padding(.vertical, 3)
    }
}
