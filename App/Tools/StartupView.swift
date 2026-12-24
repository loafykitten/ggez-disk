import HelperKit
import Observation
import SwiftUI
import SystemActions
import SystemKit

@Observable
final class StartupModel {
    struct Sections {
        var suspects: [StartupItem] = []
        var atLogin: [StartupItem] = []
        var onSchedule: [StartupItem] = []
        var whenNeeded: [StartupItem] = []

        var isEmpty: Bool {
            suspects.isEmpty && atLogin.isEmpty && onSchedule.isEmpty && whenNeeded.isEmpty
        }
    }

    private(set) var items: [StartupItem]? {
        didSet { rebuild() }
    }

    private(set) var background: [BackgroundItem]? {
        didSet { rebuildOthers() }
    }

    private(set) var sections = Sections()
    private(set) var others: [BackgroundItem] = []
    private(set) var isLoading = false
    private(set) var changing: Set<String> = []
    var showsApple = false {
        didSet { if showsApple != oldValue { rebuildSections() } }
    }

    var message: String?

    @ObservationIgnored private var ambiguousTargets: Set<String> = []
    @ObservationIgnored private unowned let system: SystemModel

    init(system: SystemModel) {
        self.system = system
    }

    /// Goes up with every look, so an earlier one that takes longer can't replace a later one.
    @ObservationIgnored private var latest = 0

    func load() async {
        latest += 1
        let number = latest
        isLoading = true
        defer { if number == latest { isLoading = false } }
        async let items = system.source.startupItems()
        async let background = system.source.backgroundItems()
        let found = await (items, background)
        if number == latest { (self.items, self.background) = found }
    }

    func set(_ item: StartupItem, isOn: Bool) async {
        guard canSwitch(item), changing.isEmpty else { return }
        changing.insert(item.id)
        defer { changing.remove(item.id) }
        message = nil
        do throws(ActionError) {
            try await system.actions.setStartupItem(item, isOn: isOn, helper: system.helper.link.client)
        } catch {
            message = error.message
        }
        // What macOS says counts, not what was asked for.
        await load()
    }

    func canSwitch(_ item: StartupItem) -> Bool {
        item.canSwitch && item.label != Helper
            .label && !isAmbiguous(item) && (item.scope != .system || system.helper.isReady)
    }

    /// Two files can use the same name. macOS runs only one of them, and a switch would be about
    /// whichever that is.
    func isAmbiguous(_ item: StartupItem) -> Bool {
        ambiguousTargets.contains(item.target(user: 0))
    }

    private func rebuild() {
        var counts: [String: Int] = [:]
        for item in items ?? [] {
            counts[item.target(user: 0), default: 0] += 1
        }
        ambiguousTargets = Set(counts.compactMap { $0.value > 1 ? $0.key : nil })
        rebuildSections()
        rebuildOthers()
    }

    private func rebuildSections() {
        var built = Sections()
        for item in items ?? [] where showsApple || !item.isFromApple {
            if item.remark != nil {
                built.suspects.append(item)
            } else {
                switch item.start {
                case .atLogin: built.atLogin.append(item)
                case .onSchedule: built.onSchedule.append(item)
                case .whenNeeded: built.whenNeeded.append(item)
                }
            }
        }
        sections = built
    }

    /// From Apple's list, those that aren't already there as a file.
    private func rebuildOthers() {
        let known = Set((items ?? []).map { $0.label.lowercased() })
        others = (background ?? []).filter { item in
            [.loginItem, .agent, .daemon, .app].contains(item.kind) && !known.contains(item.identifier.lowercased())
                && (item.isOn || item.isBlocked) && !item.identifier.hasPrefix("com.apple.")
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}

struct StartupView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: StartupModel

    init(model: StartupModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(tool: .startup, note: "Turning something off keeps its file, so you can turn it back on.") {
                Toggle("Apple's too", isOn: $state.showsApple).toggleStyle(.checkbox)
                Button("Login Items…") { open("com.apple.LoginItems-Settings.extension") }
                    .help("Apps that open when you log in are in System Settings")
                RefreshButton(isLoading: state.isLoading) { Task { await state.load() } }
            }
            if let message = state.message {
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: message,
                    onDismiss: { state.message = nil }
                )
            }
            HelperHint(text: "Switching items for the whole Mac, and Apple's own list, need the helper.")
            Divider()
            if state.items != nil {
                list
            } else {
                Loading()
            }
        }
        .task(id: model.system.helper.isReady) { await state.load() }
    }

    private func open(_ page: String) {
        if let url = URL(string: "x-apple.systempreferences:" + page) { NSWorkspace.shared.open(url) }
    }

    @ViewBuilder private var list: some View {
        let sections = state.sections
        if sections.isEmpty, state.others.isEmpty {
            EmptyResult(title: "Nothing starts by itself", symbol: "power", text: "Apart from macOS's own parts.")
        } else {
            List {
                section("Worth a look", sections.suspects)
                section("When you log in or the Mac starts", sections.atLogin)
                section("On a schedule", sections.onSchedule)
                section("When something needs it", sections.whenNeeded)
                if !state.others.isEmpty {
                    Section {
                        ForEach(state.others) { BackgroundRow(item: $0) }
                    } header: {
                        Text("Also on Apple's list")
                    } footer: {
                        Text("Apps and their parts that may run in the background. Switch them in System Settings.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private func section(_ title: String, _ items: [StartupItem]) -> some View {
        if !items.isEmpty {
            Section(title) { ForEach(items) { StartupRow(model: state, item: $0) } }
        }
    }
}

extension StartupItem {
    /// The one thing about it that's worth a second look.
    var remark: (text: String, detail: String)? {
        if isProgramMissing { return (
            "Program is missing",
            "What it should start isn't there any more. It's probably left over from something you removed."
        ) }
        if keepsFailing { return (
            "Keeps failing",
            "It was started \((runs ?? 0).formatted()) times, and the last time it ended with error \(lastExit ?? 0)."
        ) }
        if signature == .none { return (
            "Not signed",
            "Nobody vouches for this program. That's normal for your own scripts, and a reason to look twice otherwise."
        ) }
        return nil
    }
}

private struct StartupRow: View {
    let model: StartupModel
    let item: StartupItem
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                IconView(path: item.app ?? "", size: 28).opacity(item.isOn ? 1 : 0.5)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(item.label).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                        if let remark = item.remark { Tag(
                            text: remark.text,
                            symbol: "exclamationmark.triangle",
                            tint: .orange
                        ) }
                        if item.pid != nil { Tag(text: "Running", symbol: "circle.fill", tint: .green) }
                    }
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                if model.changing.contains(item.id) {
                    ProgressView().controlSize(.small)
                } else {
                    Toggle(
                        "On",
                        isOn: Binding(get: { item.isOn }, set: { isOn in Task { await model.set(item, isOn: isOn) } })
                    )
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .disabled(!model.canSwitch(item) || !model.changing.isEmpty)
                    .help(switchHelp)
                    .accessibilityLabel("\(item.label) starts by itself")
                }
                DisclosureChevron(isExpanded: $isExpanded)
            }
            if isExpanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let remark = item.remark { Text(remark.detail).fixedSize(horizontal: false, vertical: true) }
                    Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                        line(
                            "Starts",
                            ([item.script ?? item.program] + item.arguments.dropFirst()).joined(separator: " ")
                        )
                        line("Described in", item.file)
                        line("Signed by", item.signature.name)
                        if let added = item
                            .added { line("Added", added.formatted(date: .abbreviated, time: .shortened)) }
                        if let runs = item.runs { line(
                            "Started",
                            "\(runs.formatted()) \(runs == 1 ? "time" : "times") since the Mac started"
                        ) }
                    }
                }
                .font(.callout).padding(.leading, 40).padding(.bottom, 4).textSelection(.enabled)
            }
        }
        .padding(.vertical, 5)
        .contextMenu { PathMenu(path: item.file) }
    }

    private func line(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value.shortenedPath).lineLimit(3)
        }
    }

    private var subtitle: String {
        let who: String = if let app = item.app {
            ((app as NSString).lastPathComponent as NSString).deletingPathExtension
        } else if case let .developer(name, _) = item.signature {
            name
        } else {
            // Nobody to name, so say what it runs.
            ((item.script ?? item.program) as NSString).lastPathComponent
        }
        let scope = switch item.scope {
        case .user: "for you"
        case .everyone: "for every user"
        case .system: "for the whole Mac, as administrator"
        }
        return who + ", " + scope
    }

    private var switchHelp: String {
        if item.label == Helper.label { return "GGEZ System's own helper. Remove it under GGEZ System › Helper…" }
        if model
            .isAmbiguous(item)
        {
            return "Another file uses the same name, so it isn't clear which one would be switched."
        }
        if item.isFromApple { return "Part of macOS" }
        if !item.canSwitch { return "Belongs to an app. Switch it there or in System Settings." }
        return model.canSwitch(item) ? "Whether macOS starts it" : "Needs the helper"
    }
}

private struct BackgroundRow: View {
    let item: BackgroundItem

    var body: some View {
        HStack(spacing: 12) {
            IconView(path: item.place ?? "", size: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).fontWeight(.medium).lineLimit(1)
                Text([item.developer, kind].compactMap(\.self).joined(separator: ", ")).font(.callout)
                    .foregroundStyle(.secondary).lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            if item.isBlocked { Tag(text: "Turned off by you", symbol: "nosign") }
            if let use = item
                .lastUse
            {
                Text("used \(use.formatted(.relative(presentation: .named)))").font(.callout)
                    .foregroundStyle(.secondary).fixedSize()
            }
        }
        .padding(.vertical, 5)
    }

    private var kind: String? {
        switch item.kind {
        case .app: "app"
        case .loginItem: "login item"
        case .agent: "background agent"
        case .daemon: "for the whole Mac"
        default: nil
        }
    }
}
