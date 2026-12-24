import Observation
import SwiftUI
import SystemKit

@Observable
final class TimelineModel {
    private(set) var events: [SystemEvent]? {
        didSet { group() }
    }

    private(set) var isLoading = false
    @ObservationIgnored private var latest = 0
    var showsRoutine = false {
        didSet { group() }
    }

    var kind: SystemEvent.Kind? {
        didSet { group() }
    }

    /// By day, newest first.
    private(set) var days: [(day: Date, events: [SystemEvent])] = []
    private(set) var hiddenCount = 0
    private(set) var isCut = false
    private static let mostShown = 600

    @ObservationIgnored private unowned let system: SystemModel

    init(system: SystemModel) {
        self.system = system
    }

    /// `storage`: how the used space on drives changed between scans.
    func load(storage: @Sendable () async -> [SystemEvent]) async {
        latest += 1
        let number = latest
        isLoading = true
        defer { if number == latest { isLoading = false } }
        let drives = await storage()
        let found = await system.source.timeline()
        // Drives can turn up while an earlier look is still going on. The last one counts.
        guard number == latest else { return }
        events = (found + drives).sorted { ($0.date, $1.title) > ($1.date, $0.title) }
    }

    private func group() {
        let events = (events ?? []).filter { kind == nil || $0.kind == kind }
        let wanted = events.filter { showsRoutine || !$0.isRoutine }
        hiddenCount = events.count - wanted.count
        isCut = wanted.count > Self.mostShown
        let calendar = Calendar.current
        var days: [(day: Date, events: [SystemEvent])] = []
        for event in wanted.prefix(Self.mostShown) {
            let day = calendar.startOfDay(for: event.date)
            if days.last?.day == day { days[days.count - 1].events.append(event) } else { days.append((day, [event])) }
        }
        self.days = days
    }
}

struct TimelineView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: TimelineModel

    init(model: TimelineModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(
                tool: .changes,
                note: "Changes to apps are noticed when you open this page, so look in now and then."
            ) {
                Picker("Show", selection: $state.kind) {
                    Text("Everything").tag(SystemEvent.Kind?.none)
                    Divider()
                    ForEach(SystemEvent.Kind.allCases, id: \.self) { Text($0.title).tag(SystemEvent.Kind?.some($0)) }
                }
                .labelsHidden().fixedSize()
                Toggle("Routine updates", isOn: $state.showsRoutine).toggleStyle(.checkbox)
                    .help("Small updates macOS and Homebrew do by themselves")
                RefreshButton(isLoading: state.isLoading) { Task { await load() } }
            }
            Divider()
            if state.events == nil {
                Loading()
            } else if state.days.isEmpty {
                EmptyResult(
                    title: "Nothing to show", symbol: "clock",
                    text: state.hiddenCount > 0 ? "There are only routine updates here." : "Changes appear here from now on."
                )
            } else {
                List {
                    ForEach(state.days, id: \.day) { day in
                        Section(Self.title(day.day)) { ForEach(day.events) { EventRow(event: $0) } }
                    }
                    if state.isCut { Text("Older changes aren't shown.").foregroundStyle(.secondary) }
                }
            }
        }
        // The list of drives can come later than the page.
        .task(id: model.volumes.map(\.uuid)) { await load() }
    }

    private func load() async {
        let volumes = model.volumes
        await state.load {
            LaunchOptions.current.isTestMode ? [] : await inBackground { _ in StorageEvents.all(for: volumes) }
        }
    }

    private static func title(_ day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        let isThisYear = calendar.isDate(day, equalTo: .now, toGranularity: .year)
        return day
            .formatted(isThisYear ? .dateTime.weekday(.wide).day().month(.wide) : .dateTime.day().month(.wide).year())
    }
}

extension SystemEvent.Kind {
    var title: String {
        switch self {
        case .system: "macOS"
        case .app: "Apps"
        case .startupItem: "Startup items"
        case .tool: "Homebrew"
        case .storage: "Disk space"
        case .settings: "System files"
        }
    }

    var symbol: String {
        switch self {
        case .system: "apple.logo"
        case .app: "app"
        case .startupItem: "power"
        case .tool: "terminal"
        case .storage: "internaldrive"
        case .settings: "gearshape"
        }
    }
}

private struct EventRow: View {
    let event: SystemEvent

    var body: some View {
        HStack(spacing: 12) {
            if event.kind == .app, let path = event.path {
                IconView(path: path, size: 24)
            } else {
                Image(systemName: event.kind.symbol).foregroundStyle(.secondary).frame(width: 24, height: 24)
            }
            Text(event.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
            Text(verb).foregroundStyle(.secondary).fixedSize()
            Text(event.detail).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 8)
            Text(time).foregroundStyle(.secondary).monospacedDigit().help(timeHelp)
        }
        .padding(.vertical, 3)
        .contextMenu { if let path = event.path { PathMenu(path: path) } }
        .accessibilityElement(children: .combine)
    }

    private var verb: String {
        switch event.change {
        case .installed: event.kind == .startupItem ? "added" : "installed"
        case .updated: event.kind == .settings ? "changed" : "updated"
        case .removed: "removed"
        case .appeared: "first seen"
        case .grew: "grew"
        case .shrank: "shrank"
        }
    }

    private var time: String {
        guard let after = event.noticedAfter, !Calendar.current.isDate(after, inSameDayAs: event.date) else {
            return event.date.formatted(date: .omitted, time: .shortened)
        }
        return "since \(after.formatted(.dateTime.day().month(.abbreviated)))"
    }

    private var timeHelp: String {
        guard let after = event.noticedAfter else { return event.date.formatted(date: .long, time: .standard) }
        return "Happened between \(after.formatted(date: .abbreviated, time: .shortened)) and "
            + "\(event.date.formatted(date: .abbreviated, time: .shortened))"
    }
}
