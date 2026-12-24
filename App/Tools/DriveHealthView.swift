import DiskKit
import Observation
import SwiftUI
import SystemActions
import SystemKit

@Observable
final class DriveHealthModel {
    private(set) var drives: [PhysicalDrive]?
    private(set) var backup: BackupState?
    private(set) var snapshots: [LocalSnapshot]?
    private(set) var isLoading = false
    private(set) var deleting: UUID?
    var message: String?

    @ObservationIgnored private unowned let system: SystemModel

    init(system: SystemModel) {
        self.system = system
    }

    @ObservationIgnored private var latest = 0

    /// A drive can be connected while an earlier look is still going on. The last one counts.
    func load() async {
        latest += 1
        let number = latest
        isLoading = true
        defer { if number == latest { isLoading = false } }
        async let drives = system.source.drives()
        async let backup = system.source.backup()
        async let snapshots = system.source.snapshots()
        let found = await (drives, backup, snapshots)
        if number == latest { (self.drives, self.backup, self.snapshots) = found }
    }

    func delete(_ snapshot: LocalSnapshot) async {
        guard deleting == nil else { return }
        deleting = snapshot.id
        defer { deleting = nil }
        message = nil
        do throws(ActionError) {
            try await system.actions.deleteSnapshot(snapshot, helper: system.helper.link.client)
        } catch {
            message = error.message
        }
        await load()
    }
}

struct DriveHealthView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: DriveHealthModel

    init(model: DriveHealthModel) {
        state = model
    }

    var body: some View {
        VStack(spacing: 0) {
            ToolHeader(tool: .drives) { RefreshButton(isLoading: state.isLoading) { Task { await state.load() } } }
            if let message = state.message {
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: message,
                    onDismiss: { state.message = nil }
                )
            }
            Divider()
            if let drives = state.drives {
                CardColumn {
                    ForEach(drives) { DriveCard(drive: $0) }
                    if let backup = state.backup {
                        BackupCard(backup: backup)
                    } else {
                        unknown("Time Machine", "macOS didn't say whether backups are set up.")
                    }
                    if let snapshots = state.snapshots {
                        SnapshotCard(model: state, snapshots: snapshots, drive: startupDrive)
                    } else {
                        unknown("Local snapshots", "macOS didn't say whether there are any.")
                    }
                }
            } else {
                Loading()
            }
        }
        .task(id: model.volumes.map(\.mountPath)) { await state.load() }
    }

    private var startupDrive: String {
        model.volumes.first { $0.kind == .startup }?.name ?? "the startup drive"
    }

    private func unknown(_ title: String, _ text: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: "questionmark.circle").font(.title2).foregroundStyle(.secondary).frame(width: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary)
            }
        }
        .card()
    }
}

private struct DriveCard: View {
    let drive: PhysicalDrive

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: drive.isInternal ? "internaldrive" : "externaldrive").font(.title)
                    .foregroundStyle(.secondary).frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text(drive.volumes.isEmpty ? drive.name : drive.volumes.joined(separator: ", ")).font(.headline)
                    Text([drive.volumes.isEmpty ? nil : drive.name, drive.capacity.formattedSize, connection]
                        .compactMap(\.self).joined(separator: " · "))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                verdict
            }
            if let link = drive.link, link.isSlow, drive.isSolidState || link.couldBeFaster {
                note(
                    "tortoise",
                    link.couldBeFaster
                        ? "Connected at only \(speed(link)), although it says it can do more. "
                        + "A cable meant for charging, or a slow hub, is the usual reason."
                        : "Connected at only \(speed(link)). If the drive is made for more, try another cable or port."
                )
            }
            if let wear = drive.wear {
                WearView(wear: wear)
            } else {
                Text(drive
                    .isSolidState ? "This drive doesn't report how worn it is. Many USB cases don't pass that on." :
                    "This drive doesn't report its condition.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .card()
    }

    @ViewBuilder private var verdict: some View {
        if drive.isFailing == true {
            Tag(text: "Failing. Copy your files now.", symbol: "exclamationmark.octagon.fill", tint: .red)
        } else if drive.wear?.needsAttention == true {
            Tag(text: "Needs attention", symbol: "exclamationmark.triangle.fill", tint: .orange)
        } else if drive.isFailing == false {
            Tag(text: "Reports no problems", symbol: "checkmark", tint: .green)
        }
    }

    private var connection: String {
        drive.link.map { "USB at \(speed($0))" } ?? drive.connection
    }

    private func speed(_ link: PhysicalDrive.USBLink) -> String {
        let mega = Double(link.bitsPerSecond) / 1_000_000
        return mega >= 1000 ? "\((mega / 1000).formatted(.number.precision(.fractionLength(0 ... 1)))) "
            + "Gb/s" : "\(mega.formatted(.number.precision(.fractionLength(0)))) Mb/s"
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.callout).foregroundStyle(.orange).fixedSize(
            horizontal: false,
            vertical: true
        )
    }
}

private struct WearView: View {
    let wear: PhysicalDrive.Wear

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Rated life used").foregroundStyle(.secondary)
                    Spacer()
                    Text("\(wear.percentUsed)%").monospacedDigit().fontWeight(.medium)
                }
                Capsule().fill(wear.needsAttention ? AnyShapeStyle(.orange) : AnyShapeStyle(.tint)).frame(height: 6)
                    .scaleEffect(x: min(1, max(0.01, Double(wear.percentUsed) / 100)), anchor: .leading)
                    .background(.quaternary, in: .capsule).clipShape(.capsule)
            }
            .font(.callout)
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 6) {
                GridRow {
                    fact("Written so far", wear.bytesWritten?.formattedSize)
                    fact(
                        "Temperature",
                        wear.celsius
                            .map { Measurement(value: Double($0), unit: UnitTemperature.celsius).formatted(.measurement(
                                width: .abbreviated,
                                numberFormatStyle: .number.precision(.fractionLength(0))
                            )) }
                    )
                    fact("Switched on", wear.hoursOn.map { "\($0.formatted()) hours" })
                }
                GridRow {
                    fact("Read or write errors", wear.errors?.formatted())
                    fact("Spare blocks", wear.spare.map { "\($0)%" })
                    fact("Lost power suddenly", wear.unsafeShutdowns.map { $0.counted("time") })
                }
            }
        }
    }

    private func fact(_ title: String, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value ?? "Not reported").font(.callout).monospacedDigit()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct BackupCard: View {
    let backup: BackupState

    private static func isOld(_ date: Date) -> Bool {
        Date.now.timeIntervalSince(date) > 14 * 86400
    }

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: "clock.arrow.circlepath").font(.title).foregroundStyle(.secondary).frame(width: 36)
            VStack(alignment: .leading, spacing: 3) {
                Text("Time Machine").font(.headline)
                Text(text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if backup.destinations.isEmpty {
                Tag(text: "Not set up", symbol: "exclamationmark.triangle", tint: .orange)
            } else if case let .last(last, isComplete) = backup.history, isComplete || !Self.isOld(last) {
                let isOld = Self.isOld(last)
                Tag(
                    text: isOld ? "Out of date" : "Up to date",
                    symbol: isOld ? "exclamationmark.triangle" : "checkmark",
                    tint: isOld ? .orange : .green
                )
            }
        }
        .card()
    }

    private var text: String {
        if backup.destinations
            .isEmpty
        {
            return "Time Machine doesn't back up this Mac. If you use something else for backups, that's fine."
        }
        let place = "Backs up to \(backup.destinations.formatted(.list(type: .and)))."
        switch backup.history {
        case let .last(date, isComplete: false):
            return place + " One of them was last used \(date.formatted(.relative(presentation: .named))). "
                + "For the others it isn't clear."
        case let .last(date, isComplete: true): return place + " Last backup \(date.formatted(.relative(presentation: .named)))."
        case .noneYet: return place + " No backup has finished yet."
        case .noAccess: return place + " Full Disk Access is needed to see when."
        case .unclear: return place + " It isn't clear when it last did. Time Machine's own settings show it."
        }
    }
}

private struct SnapshotCard: View {
    @Environment(AppModel.self) private var model
    let state: DriveHealthModel
    let snapshots: [LocalSnapshot]
    let drive: String
    @State private var asking: LocalSnapshot?

    init(model: DriveHealthModel, snapshots: [LocalSnapshot], drive: String) {
        state = model
        self.snapshots = snapshots
        self.drive = drive
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "camera.on.rectangle").font(.title2).foregroundStyle(.secondary).frame(width: 36)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Local snapshots of \(drive)").font(.headline)
                    Text(snapshots.isEmpty
                        ? "There are none. Time Machine makes them between backups, and they can hold on to deleted files."
                        :
                        "Earlier states of the startup drive, kept by Time Machine. They hold on to files you deleted since. "
                        + "macOS removes them by itself when space runs low.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(snapshots) { snapshot in
                HStack {
                    Text(snapshot.date.formatted(date: .abbreviated, time: .shortened)).monospacedDigit()
                    Spacer()
                    if state.deleting == snapshot.id {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Delete…") { asking = snapshot }.controlSize(.small)
                            .disabled(!model.system.helper.isReady || state.deleting != nil)
                            .help(model.system.helper.isReady ? "Delete this snapshot" : "Needs the helper")
                    }
                }
                .padding(.leading, 50)
            }
        }
        .card()
        .confirmationDialog(
            "Delete the snapshot of \(drive) from \(asking?.date.formatted(date: .abbreviated, time: .shortened) ?? "")?",
            isPresented: Binding(get: { asking != nil }, set: { if !$0 { asking = nil } }), presenting: asking
        ) { snapshot in
            Button("Delete Snapshot", role: .destructive) { Task { await state.delete(snapshot) } }
        } message: { _ in
            Text(
                "You can't go back to this state any more. Your present files and backups on other drives aren't affected."
            )
        }
    }
}
