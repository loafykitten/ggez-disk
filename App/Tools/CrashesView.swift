import Observation
import SwiftUI
import SystemKit

@Observable
final class CrashesModel {
    struct Group: Identifiable {
        var name: String
        var reports: [ProblemReport]
        var id: String {
            name
        }

        var kinds: [(kind: ProblemReport.Kind, count: Int)] {
            ProblemReport.Kind.allCases.compactMap { kind in
                let count = reports.count { $0.kind == kind }
                return count > 0 ? (kind, count) : nil
            }
        }

        /// The same thing over and over is one problem, not many.
        var causes: [(reason: String, version: String, detail: String, reports: [ProblemReport])] {
            Dictionary(grouping: reports) { [$0.reason, $0.version, $0.detail] }
                .map { ($0.key[0], $0.key[1], $0.key[2], $0.value) }
                .sorted { ($0.3.count, $0.3[0].date) > ($1.3.count, $1.3[0].date) }
        }
    }

    private(set) var reports: [ProblemReport]? {
        didSet { group() }
    }

    private(set) var isLoading = false
    var showsApple = false {
        didSet { group() }
    }

    private(set) var groups: [Group] = []
    private(set) var hiddenCount = 0

    @ObservationIgnored private unowned let system: SystemModel

    init(system: SystemModel) {
        self.system = system
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        reports = await system.source.crashes()
    }

    private func group() {
        let all = reports ?? []
        // A crash of the whole Mac always matters.
        let shown = all.filter { showsApple || !$0.isFromApple || $0.kind == .panic }
        hiddenCount = all.count - shown.count
        groups = Dictionary(grouping: shown, by: \.name).map { Group(
            name: $0.key,
            reports: $0.value.sorted { $0.date > $1.date }
        ) }
        .sorted { ($0.reports.count, $0.reports[0].date) > ($1.reports.count, $1.reports[0].date) }
    }
}

struct CrashesView: View {
    @Bindable var state: CrashesModel

    init(model: CrashesModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(tool: .crashes, note: note) {
                Toggle("macOS's own parts", isOn: $state.showsApple).toggleStyle(.checkbox)
                RefreshButton(isLoading: state.isLoading) { Task { await state.load() } }
            }
            Divider()
            if state.reports == nil {
                Loading()
            } else if state.groups.isEmpty {
                EmptyResult(
                    title: "No problems on record", symbol: "checkmark.circle",
                    text: state.hiddenCount > 0
                        ? "Only parts of macOS had problems. "
                        + "That's common and rarely needs anything from you." : "macOS hasn't kept any reports about your apps."
                )
            } else {
                List(state.groups) { CrashRow(group: $0) }
            }
        }
        .task { await state.load() }
    }

    private var note: String {
        guard let first = state.reports?.last?.date
        else { return "From the reports macOS keeps. It deletes older ones by itself." }
        return "From the reports macOS kept, going back to \(first.formatted(date: .abbreviated, time: .omitted))."
    }
}

extension ProblemReport.Kind {
    func title(_ count: Int) -> String {
        switch self {
        case .crash: count.counted("crash", "crashes")
        case .hang: count.counted("hang")
        case .memory: "\(count.formatted()) × out of memory"
        case .panic: count.counted("restart")
        case .overuse: count.counted("overuse")
        }
    }

    var symbol: String {
        switch self {
        case .crash: "bolt.trianglebadge.exclamationmark"
        case .hang: "hourglass"
        case .memory: "memorychip"
        case .panic: "exclamationmark.octagon"
        case .overuse: "flame"
        }
    }
}

private struct CrashRow: View {
    let group: CrashesModel.Group
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                if group.name == "macOS" {
                    Image(systemName: "apple.logo").font(.title2).foregroundStyle(.secondary).frame(
                        width: 32,
                        height: 32
                    )
                } else {
                    IconView(image: PathIcon.image(Self.app(named: group.name)), size: 32)
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(group.name).fontWeight(.medium).lineLimit(1)
                    HStack(spacing: 6) { ForEach(group.kinds, id: \.kind) { Tag(
                        text: $0.kind.title($0.count),
                        symbol: $0.kind.symbol
                    ) } }
                }
                Spacer(minLength: 8)
                Text(group.reports[0].date.formatted(.relative(presentation: .named)))
                    .foregroundStyle(.secondary)
                DisclosureChevron(isExpanded: $isExpanded)
            }
            if isExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(Array(group.causes.prefix(10).enumerated()), id: \.offset) { _, cause in
                        HStack(alignment: .top, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(cause.reason)
                                    if cause.reports
                                        .count > 1 { Text("× \(cause.reports.count)").foregroundStyle(.secondary) }
                                }
                                Text([cause.version.isEmpty ? "" : "Version \(cause.version)", cause.detail]
                                    .filter { !$0.isEmpty }.joined(separator: " · "))
                                    .font(.callout).foregroundStyle(.secondary).lineLimit(2).textSelection(.enabled)
                            }
                            Spacer(minLength: 8)
                            Text(cause.reports[0].date.formatted(date: .abbreviated, time: .shortened)).font(.callout)
                                .foregroundStyle(.secondary)
                            Button("Show Report") { showInFinder(cause.reports[0].file) }.controlSize(.small)
                        }
                    }
                }
                .padding(.leading, 44).padding(.bottom, 4)
            }
        }
        .padding(.vertical, 6)
    }

    private static func app(named name: String) -> String {
        for folder in ["/Applications/", "/System/Applications/", "/System/Applications/Utilities/"] {
            let path = folder + name + ".app"
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return ".app"
    }
}
