import Charts
import HelperKit
import Observation
import ProcessKit
import SwiftUI
import SystemKit

@Observable
final class RecorderModel {
    enum Phase {
        case idle, starting, recording, finishing
    }

    private(set) var phase = Phase.idle
    private(set) var started = Date.now
    private(set) var freeSpace: [Int64] = []
    private(set) var fileCount = 0
    private(set) var result: RecordingResult?
    private(set) var places: [RecordingResult.Place] = []
    private(set) var isTracingWriters = false
    var problem: String?

    @ObservationIgnored private unowned let system: SystemModel
    @ObservationIgnored private var recorder: FileRecorder?
    @ObservationIgnored private var client: HelperClient?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    /// Two hours, like the helper.
    private static let longest: TimeInterval = 7200

    init(system: SystemModel) {
        self.system = system
        if let demo = system.source as? DemoSource {
            result = demo.recordingShown
            places = demo.recordingShown.places()
        }
    }

    var isRecording: Bool {
        phase == .recording
    }

    func start() async {
        guard phase == .idle else { return }
        phase = .starting
        problem = nil
        if let demo = system.source as? DemoSource {
            started = .now
            freeSpace = [demo.freeSpace(at: 0)]
            phase = .recording
            isTracingWriters = system.helper.isReady
            tick()
            return
        }
        // The helper first, so it's already watching when the first file is noted.
        client = system.helper.link.client
        isTracingWriters = false
        if let client {
            isTracingWriters = await (try? client.run(.startRecording, as: Bool.self)) == true
        }
        guard let recorder = FileRecorder() else {
            _ = try? await client?.run(.stopRecording, as: WriteTrace.self)
            problem = "macOS didn't allow watching for changes."
            phase = .idle
            return
        }
        self.recorder = recorder
        started = recorder.started
        freeSpace = [FileRecorder.freeSpace() ?? 0]
        fileCount = 0
        phase = .recording
        tick()
    }

    private func tick() {
        ticker?.cancel()
        ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, phase == .recording else { return }
                if let demo = system.source as? DemoSource {
                    freeSpace.append(demo.freeSpace(at: freeSpace.count))
                    fileCount += 37
                    continue
                }
                freeSpace.append(FileRecorder.freeSpace() ?? freeSpace.last ?? 0)
                fileCount = recorder?.fileCount ?? 0
                if Date.now.timeIntervalSince(started) > Self.longest { Task { await stop() } }
            }
        }
    }

    func stop() async {
        guard phase == .recording else { return }
        phase = .finishing
        ticker?.cancel()
        if system.source is DemoSource {
            result = (system.source as? DemoSource)?.recordingShown
            places = result?.places() ?? []
            phase = .idle
            return
        }
        guard let recorder else {
            phase = .idle
            return
        }
        freeSpace.append(FileRecorder.freeSpace() ?? freeSpace.last ?? 0)
        let space = freeSpace, ignored = [LaunchOptions.current.storage.path]
        // Files first: the trace keeps going a moment longer, so it has seen everything they have.
        let found = await inBackground { _ in recorder.finish(freeSpace: space, excluding: ignored) }
        let trace: WriteTrace? = isTracingWriters ? try? await client?.run(.stopRecording) : nil
        let (finalResult, finalPlaces) = await inBackground { _ in
            let merged = trace.map { found.attributed(with: $0) } ?? found
            return (merged, merged.places())
        }
        result = finalResult
        places = finalPlaces
        self.recorder = nil
        client = nil
        phase = .idle
    }

    func clear() {
        result = nil
        places = []
    }
}

struct RecorderView: View {
    @Environment(AppModel.self) private var model
    let state: RecorderModel

    init(model: RecorderModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(
                tool: .recorder,
                note: "Records which files appear or change anywhere on this Mac, not what's in them."
            ) {
                button
            }
            if let problem = state.problem {
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: problem,
                    onDismiss: { state.problem = nil }
                )
            }
            HelperHint(text: "The helper can also tell which program wrote each file.")
            Divider()
            switch state.phase {
            case .starting, .finishing: Loading(text: state.phase == .finishing ? "Looking at what's there now…" : nil)
            case .recording: RecordingNow(model: state)
            case .idle:
                if let result = state.result {
                    RecordingResultView(result: result, places: state.places)
                } else {
                    EmptyResult(
                        title: "Ready to record", symbol: "record.circle",
                        text: "Start, then run an installer, a build or a game. "
                            + "Stop when it's done to see what it wrote and how much space it took."
                    )
                }
            }
        }
    }

    @ViewBuilder private var button: some View {
        if state.phase == .recording {
            Button("Stop", systemImage: "stop.fill") { Task { await state.stop() } }
                .buttonStyle(.glassProminent).tint(.red).controlSize(.large)
        } else {
            Button(state.result == nil ? "Start Recording" : "Record Again", systemImage: "record.circle") {
                Task { await state.start() }
            }
            .buttonStyle(.glassProminent).controlSize(.large).disabled(state.phase != .idle)
        }
    }
}

private struct RecordingNow: View {
    let model: RecorderModel

    var body: some View {
        let used = max(0, (model.freeSpace.first ?? 0) - (model.freeSpace.last ?? 0))
        CardColumn {
            HStack(spacing: 14) {
                StatTile(
                    title: "Recording",
                    value: Duration.seconds(model.freeSpace.count - 1).formatted(.time(pattern: .minuteSecond)),
                    detail: model.isTracingWriters ? "With program names" : "Files only", tint: .red,
                    symbol: "record.circle"
                )
                StatTile(title: "Files touched", value: model.fileCount.formatted())
                StatTile(title: "Space taken so far", value: used.formattedSize)
            }
            SpaceChart(freeSpace: model.freeSpace)
            Text(
                "You can switch to other apps and tools. The recording goes on until you stop it, for two hours at most."
            )
            .font(.callout).foregroundStyle(.secondary)
        }
    }
}

/// Space taken since the start, second by second.
private struct SpaceChart: View {
    let freeSpaceCount: Int
    let points: [Point]
    @State private var second: Int?

    struct Point: Identifiable {
        var id: Int
        var used: Int64
    }

    init(freeSpace: [Int64]) {
        freeSpaceCount = freeSpace.count
        let first = freeSpace.first ?? 0
        // More than a few hundred points can't be told apart anyway. Keep the highest of each group,
        // so the peak in the chart is the peak in the numbers.
        let step = max(1, freeSpace.count / 400)
        points = stride(from: 0, to: freeSpace.count, by: step).map { start in
            Point(id: start, used: first - (freeSpace[start ..< min(start + step, freeSpace.count)].min() ?? first))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Space taken over time").font(.headline)
                Spacer()
                if let second, let point = points.last(where: { $0.id <= second }) {
                    Text(
                        "\(point.used.formattedSize) after \(Duration.seconds(point.id).formatted(.time(pattern: .minuteSecond)))"
                    )
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Chart {
                ForEach(points) { point in
                    AreaMark(x: .value("Seconds", point.id), y: .value("Taken", point.used))
                        .foregroundStyle(.tint.opacity(0.12))
                    LineMark(x: .value("Seconds", point.id), y: .value("Taken", point.used)).foregroundStyle(.tint)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                if let second, let point = points.last(where: { $0.id <= second }) {
                    RuleMark(x: .value("Seconds", point.id)).foregroundStyle(.secondary.opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(x: .value("Seconds", point.id), y: .value("Taken", point.used)).foregroundStyle(.tint)
                        .symbolSize(70)
                }
            }
            .chartHover($second)
            .chartXScale(domain: 0 ... max(10, freeSpaceCount - 1))
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 6)) { value in
                    AxisValueLabel {
                        if let seconds = value
                            .as(Int.self) { Text(Duration.seconds(seconds).formatted(.time(pattern: .minuteSecond))) }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.18))
                    AxisValueLabel { if let bytes = value.as(Int64.self) { Text(bytes.formattedSize) } }
                }
            }
            .frame(height: 170)
        }
        .card()
    }
}

private struct RecordingResultView: View {
    let result: RecordingResult
    let places: [RecordingResult.Place]
    @State private var showsAllFiles = false

    var body: some View {
        CardColumn {
            if result.isIncomplete {
                Label(
                    "So much happened that macOS couldn't report all of it. Some files may be missing here.",
                    systemImage: "exclamationmark.triangle"
                )
                .foregroundStyle(.orange).font(.callout)
            }
            HStack(spacing: 14) {
                StatTile(
                    title: "New files",
                    value: result.newSize.formattedSize,
                    detail: result.newFiles.count.counted("file")
                )
                StatTile(title: "Most space taken", value: result.peakUse.formattedSize, detail: "At any moment")
                StatTile(
                    title: "Left behind", value: abs(result.finalUse).formattedSize,
                    detail: result.finalUse < 0 ? "Less in use than before" : "More in use than before"
                )
                StatTile(
                    title: "Changed or gone",
                    value: (result.changedFiles.count + result.goneCount).formatted(),
                    detail: "Files"
                )
            }
            if result.freeSpace.count > 2 { SpaceChart(freeSpace: result.freeSpace) }
            if !places.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Where the new files went").font(.headline)
                    ForEach(places) { PlaceRow(place: $0, largest: places.first?.size ?? 0) }
                }
                .card()
            }
            if let writers = result.writers, !writers.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Who wrote").font(.headline)
                    Text("Matched by file name, so a common name can end up with the wrong program.").font(.callout)
                        .foregroundStyle(.secondary)
                    ForEach(writers.prefix(12)) { writer in
                        HStack {
                            Text(writer.name).fontWeight(.medium)
                            Spacer()
                            Text(writer
                                .newFiles > 0 ?
                                "\(writer.newFiles.counted("new file")), \(writer.newSize.formattedSize)" :
                                "no new files")
                                .foregroundStyle(.secondary)
                            Text("\(writer.bytesWritten.formattedSize) written").monospacedDigit().frame(
                                width: 150,
                                alignment: .trailing
                            )
                        }
                    }
                }
                .card()
            }
            files("Largest new files", result.newFiles)
            files("Changed files", result.changedFiles)
            Text("Recorded \(result.started.formatted(date: .abbreviated, time: .shortened)), for "
                + Duration.seconds(result.ended.timeIntervalSince(result.started)).formatted(.units(
                    allowed: [.minutes, .seconds],
                    width: .wide
                ))
                + ". Anything else that ran at the same time is in here too.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func files(_ title: String, _ files: [RecordingResult.File]) -> some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 7) {
                Text(title).font(.headline).padding(.bottom, 3)
                ForEach(files.prefix(showsAllFiles ? 200 : 8)) { file in
                    HStack(spacing: 10) {
                        PathText(path: file.path)
                        Spacer(minLength: 8)
                        if let writer = file.writer { Text(writer).foregroundStyle(.secondary).lineLimit(1) }
                        Text(file.size.formattedSize).monospacedDigit().frame(width: 80, alignment: .trailing)
                    }
                    .font(.callout)
                    .contextMenu { PathMenu(path: file.path) }
                }
                if !showsAllFiles, files.count > 8 {
                    Button("Show more") { showsAllFiles = true }.buttonStyle(.link)
                } else if files.count > 200 {
                    Text("and \((files.count - 200).formatted()) more").font(.callout).foregroundStyle(.secondary)
                }
            }
            .card()
        }
    }
}

private struct PlaceRow: View {
    let place: RecordingResult.Place
    let largest: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 10) {
                PathText(path: place.path).fontWeight(.medium)
                Spacer(minLength: 8)
                if let writer = place.writer { Text("mostly \(writer)").foregroundStyle(.secondary).lineLimit(1) }
                Text(place.files.counted("file")).foregroundStyle(.secondary).frame(width: 90, alignment: .trailing)
                Text(place.size.formattedSize).monospacedDigit().frame(width: 80, alignment: .trailing)
            }
            Capsule().fill(.tint).frame(height: 4)
                .scaleEffect(x: max(0.005, Double(place.size) / Double(max(1, largest))), anchor: .leading)
                .background(.quaternary.opacity(0.5), in: .capsule).clipShape(.capsule)
        }
        .contextMenu { PathMenu(path: place.path) }
    }
}
