import DiskKit
import FileOps
import Observation
import SwiftUI

@Observable
final class ArchivesModel {
    enum Work: Equatable {
        case remembering(String)
        case checking(UUID)
        case forgetting
    }

    private(set) var archives: [Archive]?
    /// Where the folders are now, for those whose drive is connected.
    private(set) var places: [UUID: String] = [:]
    private(set) var work: Work?
    private(set) var progress = ArchiveChecker.Progress()
    private(set) var reports: [UUID: ArchiveReport] = [:]
    var problem: String?

    @ObservationIgnored private var volumes: [Volume] = []
    @ObservationIgnored private var checker: ArchiveChecker?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private let isDemo = LaunchOptions.current.isDemo

    private nonisolated static func makeChecker() -> ArchiveChecker {
        ArchiveChecker(folder: LaunchOptions.current.storage.appending(path: "Archives"))
    }

    @ObservationIgnored private var latest = 0

    func load(volumes: [Volume]) async {
        self.volumes = volumes
        latest += 1
        let number = latest
        if isDemo {
            if archives == nil { (archives, reports) = DemoSource.archives }
            places = Dictionary((archives ?? []).map { ($0.id, $0.path) }) { first, _ in first }
            return
        }
        let found = await inBackground { _ in
            let archives = Self.makeChecker().archives()
            let places = archives
                .compactMap { archive in archive.currentPath(volumes: volumes).map { (archive.id, $0) } }
            return (archives, Dictionary(places) { first, _ in first })
        }
        // Looking for a slow drive can take longer than changing the list.
        if number == latest { (archives, places) = found }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Remember"
        panel.message = "Choose a folder that shouldn't change any more, such as finished projects or old photos."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var path = url.path(percentEncoded: false)
        if path.count > 1, path.hasSuffix("/") { path.removeLast() }
        Task { await remember(path) }
    }

    func remember(_ path: String, replacing old: Archive? = nil) async {
        await perform(.remembering((path as NSString).lastPathComponent)) { checker throws(OperationError) in
            try (checker.remember(path, replacing: old).id, nil)
        }
    }

    func check(_ archive: Archive, at path: String) async {
        await perform(.checking(archive.id)) { checker throws(OperationError) in try (
            archive.id,
            checker.check(archive, at: path)
        ) }
    }

    private func perform(
        _ work: Work, _ body: @escaping @Sendable (ArchiveChecker) throws(OperationError) -> (UUID, ArchiveReport?)
    ) async {
        guard self.work == nil, !isDemo else { return }
        let checker = Self.makeChecker()
        self.checker = checker
        self.work = work
        problem = nil
        progress = ArchiveChecker.Progress()
        ticker = Task {
            while !Task.isCancelled {
                progress = checker.currentProgress
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        // Reading for hours must not hold one of the few threads everything else needs.
        let result = await FileOperations.onWorkerThread { () -> Result<(UUID, ArchiveReport?), OperationError> in
            do throws(OperationError) { return try .success(body(checker)) } catch { return .failure(error) }
        }
        ticker?.cancel()
        self.checker = nil
        self.work = nil
        latest += 1
        switch result {
        // Something that was stopped says nothing, so what was known before stays.
        case let .success((id, report)): if report?.wasCancelled != true { reports[id] = report }
        case .failure(.cancelled): break
        case let .failure(error): problem = error.message
        }
        await load(volumes: volumes)
    }

    func cancel() {
        checker?.cancel()
    }

    func forget(_ archive: Archive) async {
        guard work == nil, !isDemo else { return }
        work = .forgetting
        latest += 1
        await inBackground { _ in Self.makeChecker().forget(archive) }
        work = nil
        reports[archive.id] = nil
        await load(volumes: volumes)
    }
}

struct ArchivesView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: ArchivesModel

    init(model: ArchivesModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(
                tool: .archives,
                note: "Remembers a checksum for every file, so you can find out later whether anything was damaged."
            ) {
                Button("Remember a Folder…", systemImage: "plus") { state.chooseFolder() }
                    .buttonStyle(.glassProminent).disabled(state.work != nil)
            }
            if let problem = state.problem {
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: problem,
                    onDismiss: { state.problem = nil }
                )
            }
            if case let .remembering(name) = state.work { WorkStrip(model: state, title: "Reading “\(name)”") }
            Divider()
            if let archives = state.archives {
                if archives.isEmpty {
                    EmptyResult(
                        title: "No folders remembered yet", symbol: "archivebox",
                        text: "Good for things you keep but rarely open, on a drive in a drawer. Check them once or twice a year."
                    )
                } else {
                    CardColumn { ForEach(archives) { ArchiveCard(model: state, archive: $0) } }
                }
            } else {
                Loading()
            }
        }
        .task(id: model.volumes) { await state.load(volumes: model.volumes) }
    }
}

private struct WorkStrip: View {
    let model: ArchivesModel
    let title: String

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(title).fontWeight(.medium)
                    Spacer()
                    if model.progress.bytesTotal > 0 {
                        Text("\(model.progress.bytesDone.formattedSize) of \(model.progress.bytesTotal.formattedSize)")
                            .foregroundStyle(.secondary).monospacedDigit()
                    }
                }
                if let fraction = model.progress.fraction {
                    ProgressView(value: fraction)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(model.progress.name.isEmpty ? " " : model.progress.name).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Button("Stop") { model.cancel() }
        }
        .font(.callout).padding(.horizontal, 20).padding(.vertical, 10)
    }
}

private struct ArchiveCard: View {
    @Environment(AppModel.self) private var model
    let state: ArchivesModel
    let archive: Archive
    @State private var isForgetting = false
    @State private var isRenewing = false

    init(model: ArchivesModel, archive: Archive) {
        state = model
        self.archive = archive
    }

    var body: some View {
        let place = state.places[archive.id]
        let report = state.reports[archive.id]
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                IconView(image: PathIcon.image("/folder"), size: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(archive.name).font(.headline)
                    PathText(path: place ?? archive.path).font(.callout).foregroundStyle(.secondary)
                    Text(
                        "\(archive.fileCount.counted("file")), \(archive.size.formattedSize), "
                            + "remembered \(archive.remembered.formatted(date: .abbreviated, time: .omitted))"
                    )
                    .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                status(report)
            }
            if state.work == .checking(archive.id) {
                WorkStrip(model: state, title: "Checking").padding(.horizontal, -20)
            } else {
                if let report, !report.isIntact {
                    ReportView(report: report)
                } else if let added = archive.added, added > 0 {
                    Text("\(added.counted("new file")) since it was remembered. They have no checksums yet.")
                        .font(.callout).foregroundStyle(.secondary).padding(.leading, 50)
                }
                HStack {
                    if place == nil { Label(
                        "Connect its drive to check it",
                        systemImage: "externaldrive.badge.questionmark"
                    ).foregroundStyle(.secondary).font(.callout) }
                    Spacer()
                    Menu("More") {
                        Button("Remember As It Is Now…") { isRenewing = true }.disabled(place == nil)
                        Button("Forget…", role: .destructive) { isForgetting = true }
                    }
                    .fixedSize()
                    Button("Check Now") { if let place { Task { await state.check(archive, at: place) } } }
                        .disabled(place == nil)
                }
                .disabled(state.work != nil)
            }
        }
        .card()
        .confirmationDialog("Forget the checksums of “\(archive.name)”?", isPresented: $isForgetting) {
            Button("Forget", role: .destructive) { Task { await state.forget(archive) } }
        } message: {
            Text("The folder itself isn't touched.")
        }
        .confirmationDialog("Remember “\(archive.name)” as it is now?", isPresented: $isRenewing) {
            Button("Remember") { if let place { Task { await state.remember(place, replacing: archive) } } }
        } message: {
            Text("The earlier checksums are replaced, so damage that's already there can't be found any more.")
        }
    }

    private func status(_ report: ArchiveReport?) -> some View {
        VStack(alignment: .trailing, spacing: 4) {
            switch archive.wasIntact {
            case true?: Tag(text: "Intact", symbol: "checkmark", tint: .green)
            case false?:
                let isDamaged = report?.problems.contains { $0.kind == .damaged } == true
                Tag(
                    text: isDamaged ? "Damaged files" : "Not the same",
                    symbol: "exclamationmark.triangle",
                    tint: isDamaged ? .red : .orange
                )
            case nil: Tag(text: "Not checked yet")
            }
            if let checked = archive
                .checked
            {
                Text("checked \(checked.formatted(.relative(presentation: .named)))").font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct ReportView: View {
    let report: ArchiveReport

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(ArchiveReport.Problem.Kind.allCases, id: \.self) { kind in
                let problems = report.problems.filter { $0.kind == kind }
                if !problems.isEmpty {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("\(problems.count.counted("file")) \(Self.title(kind))").fontWeight(.medium)
                            .foregroundStyle(kind == .damaged ? .red : .primary)
                        Text(Self.explanation(kind)).foregroundStyle(.secondary)
                        ForEach(problems.prefix(6)) { PathText(path: $0.path).foregroundStyle(.secondary) }
                        if problems
                            .count >
                            6 { Text("and \((problems.count - 6).formatted()) more").foregroundStyle(.secondary) }
                    }
                }
            }
            Text("\(report.intact.counted("file")) intact" +
                (report.added > 0 ? ", \(report.added.counted("new file")) since" : "")).foregroundStyle(.secondary)
        }
        .font(.callout).padding(.leading, 50)
    }

    private static func title(_ kind: ArchiveReport.Problem.Kind) -> String {
        switch kind {
        case .damaged: "damaged"
        case .missing: "missing"
        case .unreadable: "couldn't be read"
        case .edited: "changed"
        }
    }

    private static func explanation(_ kind: ArchiveReport.Problem.Kind) -> String {
        switch kind {
        case .damaged: "The contents differ although the date is the same. Restore these from another copy, and check the drive."
        case .missing: "They were moved, renamed or deleted."
        case .unreadable: "The drive gave an error, or you aren't allowed to open them."
        case .edited: "They have a new date, so they were probably edited."
        }
    }
}
