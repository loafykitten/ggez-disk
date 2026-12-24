import Charts
import Observation
import ProcessKit
import SwiftUI
import SystemKit

@Observable
final class PerformanceModel {
    enum Order: String, CaseIterable, Identifiable {
        case cpu = "Processor", memory = "Memory", writing = "Writing", watts = "Energy"
        var id: Self {
            self
        }
    }

    struct Moment: Identifiable {
        var id: Int
        var cpu: Double
        var memory: Double
        var watts: Double?
    }

    private(set) var load: SystemLoad?
    private(set) var power: PowerSample?
    private(set) var history: [Moment] = []
    private(set) var apps: [AppLoad]?
    private(set) var hiddenProcesses = 0
    private(set) var heat = ProcessInfo.processInfo.thermalState
    var order = Order.cpu {
        didSet { sort() }
    }

    static let interval = 2
    private static let kept = 90

    @ObservationIgnored private unowned let system: SystemModel
    @ObservationIgnored private var meter = LoadMeter()
    @ObservationIgnored private var counter = 0
    @ObservationIgnored private var all: [AppLoad] = []

    init(system: SystemModel) {
        self.system = system
    }

    /// Runs only as long as the view that calls it is on screen.
    func watch() async {
        // What happened while nobody was looking isn't "now".
        meter = LoadMeter()
        (history, load, apps, power, all) = ([], nil, nil, nil, [])
        _ = meter.system()
        let first = await system.source.usage()
        guard !Task.isCancelled else { return }
        _ = meter.apps(first)
        try? await Task.sleep(for: .milliseconds(700))
        while !Task.isCancelled {
            async let power = system.source.power()
            let usage = await system.source.usage()
            guard !Task.isCancelled else { return }
            var load = meter.system()
            if let demo = system.source as? DemoSource { load = demo.load(at: counter) }
            all = meter.apps(usage) ?? []
            self.load = load
            hiddenProcesses = usage.hiddenProcesses
            heat = ProcessInfo.processInfo.thermalState
            sort()
            // The helper measures for a second, so this comes a little later than the rest.
            let sample = await power
            guard !Task.isCancelled else { return }
            self.power = sample
            counter += 1
            history.append(Moment(
                id: counter, cpu: load.cpu, memory: Double(load.memoryUsed) / Double(max(1, load.memoryTotal)),
                watts: sample?.total
            ))
            if history.count > Self.kept { history.removeFirst(history.count - Self.kept) }
            try? await Task.sleep(for: .seconds(sample == nil ? Double(Self.interval) : Double(Self.interval) - 1))
        }
    }

    private func sort() {
        let key: (AppLoad) -> Double = switch order {
        case .cpu: { $0.cpu }
        case .memory: { Double($0.memory) }
        case .writing: { $0.writing }
        case .watts: { $0.watts }
        }
        apps = Array(all.sorted { (key($0), $1.name) > (key($1), $0.name) }.prefix(40))
    }
}

struct PerformanceView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: PerformanceModel

    init(model: PerformanceModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(
                tool: .performance,
                note: "Measured every \(PerformanceModel.interval) seconds, only while this page is open."
            ) { EmptyView() }
            if state.hiddenProcesses > 0 {
                HelperHint(
                    text: "\(state.hiddenProcesses.counted("process", "processes")) of macOS and the chip's power use can't be seen."
                )
            }
            Divider()
            if let load = state.load, let apps = state.apps {
                CardColumn(maxWidth: 1000) {
                    tiles(load)
                    charts
                    table(apps)
                }
            } else {
                Loading(text: "Measuring…")
            }
        }
        .task(id: model.system.helper.isReady) { await state.watch() }
    }

    private func tiles(_ load: SystemLoad) -> some View {
        HStack(spacing: 14) {
            StatTile(
                title: "Processor",
                value: load.cpu.formatted(.percent.precision(.fractionLength(0))),
                detail: "Of all cores"
            )
            StatTile(
                title: "Memory", value: load.memoryUsed.formattedMemory,
                detail: "Of \(load.memoryTotal.formattedMemory), \(pressure(load).lowercased())",
                tint: load.pressure == .normal ? nil : .orange,
                symbol: load.pressure == .normal ? nil : "exclamationmark.triangle"
            )
            StatTile(
                title: "Swapped out",
                value: load.swapUsed.formattedMemory,
                detail: load.swapUsed > 1 << 30 ? "Memory that didn't fit" : "Memory on the drive"
            )
            StatTile(
                title: "Heat",
                value: heat.title,
                detail: heat.detail,
                tint: heat.isHot ? .orange : nil,
                symbol: heat.isHot ? "thermometer.high" : nil
            )
            if let power = state.power {
                StatTile(
                    title: "Chip power",
                    value: watts(power.total),
                    detail: "Estimate. Graphics: \(watts(power.gpu))"
                )
            }
        }
    }

    private func pressure(_ load: SystemLoad) -> String {
        switch load.pressure {
        case .normal: "Enough free"
        case .high: "Getting tight"
        case .critical: "Very tight"
        }
    }

    /// The helper gives more steps than macOS tells apps.
    private var heat: (title: String, detail: String, isHot: Bool) {
        switch state.power?.heat ?? "" {
        case "Moderate": return ("Warm", "Slowed down a little", true)
        case "Heavy": return ("Hot", "Slowed down", true)
        case "Trapping", "Sleeping": return ("Too hot", "Slowed down a lot", true)
        default: break
        }
        return switch state.heat {
        case .nominal: ("Normal", "Running at full speed", false)
        case .fair: ("Warm", "Fans may speed up", false)
        case .serious: ("Hot", "Slowed down", true)
        case .critical: ("Too hot", "Slowed down a lot", true)
        @unknown default: ("Unknown", "", false)
        }
    }

    private var charts: some View {
        HStack(spacing: 14) {
            LoadChart(title: "Processor", points: state.history.map { ($0.id, $0.cpu) }, top: 1) {
                $0.formatted(.percent.precision(.fractionLength(0)))
            }
            LoadChart(title: "Memory", points: state.history.map { ($0.id, $0.memory) }, top: 1) {
                $0.formatted(.percent.precision(.fractionLength(0)))
            }
            if state.power != nil {
                LoadChart(
                    title: "Chip power",
                    points: state.history.compactMap { point in point.watts.map { (point.id, $0) } },
                    top: nil
                ) { watts($0) }
            }
        }
    }

    private func table(_ apps: [AppLoad]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Apps").font(.headline)
                Spacer()
                Picker("Sort by", selection: $state.order) {
                    ForEach(PerformanceModel.Order.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(.bottom, 10)
            LoadHeader(order: state.order)
            Divider()
            ForEach(apps) { LoadRow(app: $0) }
        }
        .card()
    }
}

private func watts(_ value: Double) -> String {
    value.formatted(.number.precision(.fractionLength(1))) + " W"
}

nonisolated extension Int64 {
    /// Memory comes in powers of two, unlike drives.
    var formattedMemory: String {
        formatted(.byteCount(style: .memory, spellsOutZero: false))
    }
}

private enum LoadColumn {
    static let widths: [CGFloat] = [80, 90, 90, 80]
}

private struct LoadHeader: View {
    let order: PerformanceModel.Order

    var body: some View {
        HStack(spacing: 10) {
            Text("Name")
            Spacer()
            ForEach(Array(PerformanceModel.Order.allCases.enumerated()), id: \.element) { index, column in
                Text(column.rawValue).fontWeight(column == order ? .semibold : .regular)
                    .foregroundStyle(column == order ? .primary : .secondary)
                    .frame(width: LoadColumn.widths[index], alignment: .trailing)
            }
        }
        .font(.callout).foregroundStyle(.secondary).padding(.bottom, 6)
    }
}

private struct LoadRow: View {
    let app: AppLoad

    var body: some View {
        HStack(spacing: 10) {
            IconView(image: PathIcon.image(app.path.hasSuffix(".app") ? app.path : ""), size: 20)
            Text(app.name).lineLimit(1).truncationMode(.middle)
            if app.pids
                .count >
                1 { Text(app.pids.count.counted("process", "processes")).font(.caption).foregroundStyle(.secondary) }
            Spacer(minLength: 8)
            Group {
                cell(app.cpu.formatted(.percent.precision(.fractionLength(app.cpu < 0.1 ? 1 : 0))), 0)
                    .help("100% is one core fully busy")
                cell(app.memory.formattedMemory, 1)
                cell(app.writing < 1000 ? "–" : Int64(app.writing).formattedSize + "/s", 2)
                cell(app.watts < 0.005 ? "–" : app.watts.formatted(.number.precision(.fractionLength(2))) + " W", 3)
            }
            .monospacedDigit()
        }
        .padding(.vertical, 5)
        .contextMenu { if !app.path.isEmpty { PathMenu(path: app.path) } }
        .accessibilityElement(children: .combine)
    }

    private func cell(_ text: String, _ column: Int) -> some View {
        Text(text).frame(width: LoadColumn.widths[column], alignment: .trailing)
    }
}

/// One measurement over the last few minutes.
private struct LoadChart: View {
    let title: String
    let points: [(id: Int, value: Double)]
    let top: Double?
    let format: (Double) -> String
    @State private var selected: Int?

    var body: some View {
        let last = points.last?.id ?? 0
        let picked = selected.flatMap { place in points.min { abs($0.id - last - place) < abs($1.id - last - place) } }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                if let picked {
                    Text(
                        "\(format(picked.value)), \(((last - picked.id) * PerformanceModel.interval).formatted()) s ago"
                    )
                    .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                }
            }
            Chart {
                ForEach(points, id: \.id) { point in
                    AreaMark(x: .value("Time", point.id - last), y: .value(title, point.value))
                        .foregroundStyle(.tint.opacity(0.12))
                    LineMark(x: .value("Time", point.id - last), y: .value(title, point.value)).foregroundStyle(.tint)
                        .lineStyle(StrokeStyle(lineWidth: 2))
                }
                if let picked {
                    RuleMark(x: .value("Time", picked.id - last)).foregroundStyle(.secondary.opacity(0.5))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                    PointMark(x: .value("Time", picked.id - last), y: .value(title, picked.value))
                        .foregroundStyle(.tint).symbolSize(60)
                }
            }
            .chartHover($selected)
            .chartXScale(domain: -89 ... 0)
            .chartYScale(domain: 0 ... (top ?? max(10, (points.map(\.value).max() ?? 0) * 1.15)))
            .chartXAxis {
                AxisMarks(values: [-88, -44, 0]) { value in
                    AxisValueLabel(anchor: value.index == 0 ? .topLeading : value.index == 2 ? .topTrailing : .top) {
                        if let step = value
                            .as(Int.self)
                        {
                            Text(step == 0 ? "now" : "\((-step * PerformanceModel.interval / 60).formatted()) min")
                        }
                    }
                }
            }
            .chartYAxis {
                AxisMarks(values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.18))
                    AxisValueLabel { if let number = value.as(Double.self) { Text(format(number)) } }
                }
            }
            .frame(height: 110)
        }
        .card()
    }
}
