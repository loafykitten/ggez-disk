import DiskKit
import FileOps
import SwiftUI

/// What grew and shrank since an earlier scan.
struct ChangesView: View {
    let session: ScanSession
    let tree: FileTree
    @State private var showsOverTime = false

    var body: some View {
        VStack(spacing: 0) {
            if session.phase == .finished(.complete), !session.changes.isUnrecognizable {
                Picker("Compare", selection: $showsOverTime) {
                    Text("Since One Scan").tag(false)
                    Text("Over Time").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize().padding(.top, 10)
                .onChange(of: showsOverTime) { session.selection = [] }
            }
            if showsOverTime { GrowthView(session: session, tree: tree) } else { comparison }
        }
    }

    @ViewBuilder private var comparison: some View {
        let changes = session.changes
        if session.phase != .finished(.complete) {
            message(
                "Finish a scan to compare it",
                "clock.arrow.circlepath",
                "This scan is incomplete, so comparing it with an earlier one would be misleading."
            )
        } else if !changes.isReady {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let result = changes.result, let scan = session.snapshot?.scan, result.scan == scan {
            VStack(spacing: 0) {
                ChangesHeader(session: session, result: result)
                Divider()
                if result.grew.isEmpty, result.shrank.isEmpty {
                    message(
                        "Nothing changed much",
                        "equal.circle",
                        "No folder or file grew or shrank by more than \(ScanComparison.smallestChange.formattedSize)."
                    )
                } else {
                    list(result)
                }
            }
        } else if changes.isUnrecognizable {
            message(
                "This drive can't be compared",
                "questionmark.circle",
                "It has no ID to recognise it by, so GGEZ System couldn't be sure it's the same drive next time."
            )
        } else if changes.couldNotSave {
            message(
                "Couldn't remember this scan",
                "exclamationmark.triangle",
                "GGEZ System couldn't save its sizes, so there will be nothing to compare with next time."
            )
        } else {
            message(
                "This is the first scan",
                "clock.arrow.circlepath",
                "GGEZ System remembers its sizes on this Mac. Scan again in a few days to see what grew."
            )
        }
    }

    private func message(_ title: String, _ symbol: String, _ text: String) -> some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(text))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func list(_ result: ScanChanges.Result) -> some View {
        let largest = max(result.grew.first?.change.amount ?? 0, result.shrank.first?.change.amount ?? 0)
        return ItemTable(session: session, tree: tree) {
            if !result.grew.isEmpty {
                Section("Grew") {
                    ForEach(result.grew) { row in
                        // Items without an ID can't be selected, and need a tag that isn't one.
                        ChangeRow(session: session, tree: tree, row: row, isGrowth: true, largest: largest)
                            .tag(row.node ?? .max)
                            .selectionDisabled(row.node == nil)
                    }
                }
            }
            if !result.shrank.isEmpty {
                Section("Shrank or went away") {
                    ForEach(result.shrank) { row in
                        ChangeRow(session: session, tree: tree, row: row, isGrowth: false, largest: largest)
                            .selectionDisabled()
                    }
                }
            }
        }
    }
}

private struct ChangesHeader: View {
    let session: ScanSession
    let result: ScanChanges.Result
    @State private var isForgetting = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(headline).font(.title3.weight(.semibold))
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            Menu {
                ForEach(session.changes.baselines) { record in
                    Button {
                        session.changes.compare(with: record)
                    } label: {
                        if record.id == result.baseline.id { Image(systemName: "checkmark") }
                        Text(record.date, format: .dateTime.year().month().day().hour().minute())
                    }
                }
                Divider()
                Button("Forget Earlier Scans…", role: .destructive) { isForgetting = true }
            } label: {
                Text("Since \(result.baseline.date.formatted(.dateTime.month().day().hour().minute()))")
            }
            .fixedSize()
            .help("Choose which earlier scan to compare with")
        }
        .padding(.horizontal, 18).padding(.vertical, 12)
        .confirmationDialog("Forget earlier scans of \(session.name)?", isPresented: $isForgetting) {
            Button("Forget", role: .destructive) { session.changes.forgetEarlier() }
        } message: {
            Text("Only the remembered sizes are removed. None of your files change.")
        }
    }

    private var headline: String {
        let total = result.comparison.total
        let subject = session.volume == nil ? "bigger" : "more in use"
        let opposite = session.volume == nil ? "smaller" : "less in use"
        if abs(total) < ScanComparison.smallestChange { return "About the same size as before" }
        return "\(abs(total).formattedSize) \(total > 0 ? subject : opposite)"
    }

    private var note: String? {
        let comparison = result.comparison
        if comparison.newlyReadable > 0 {
            return "\(comparison.newlyReadable.formattedSize) in folders that couldn't be read last time isn't counted as growth."
        }
        if comparison.noLongerReadable > 0 {
            return "Some folders could be read last time but not now. They're left out."
        }
        return nil
    }
}

private struct ChangeRow: View {
    let session: ScanSession
    let tree: FileTree
    let row: ScanChanges.Row
    let isGrowth: Bool
    let largest: Int64
    @State private var isHovering = false

    var body: some View {
        let change = row.change
        HStack(spacing: 10) {
            icon.resizable().frame(width: 26, height: 26)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(change.path.last?.replacing(":", with: "/") ?? "").lineLimit(1).truncationMode(.middle)
                    Text(location).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 8)
                }
                Capsule().fill(isGrowth ? AnyShapeStyle(.tint) : AnyShapeStyle(.green)).frame(height: 4)
                    .scaleEffect(x: max(0.01, Double(change.amount) / Double(max(1, largest))), anchor: .leading)
                    .background(.quaternary.opacity(0.5), in: .capsule)
                    .clipShape(.capsule)
            }
            // Always takes its space, so the bars line up.
            ZStack {
                if let node, isGrowth, !change.isSynthetic {
                    SelectableBasketButton(session: session, node: node, isHovering: isHovering)
                }
            }
            .frame(width: 20)
            VStack(alignment: .trailing, spacing: 2) {
                Text((isGrowth ? "+" : "−") + change.amount.formattedSize).fontWeight(.medium).monospacedDigit()
                Text(detail).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .frame(width: 120, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .modifier(DragSource(item: isGrowth && !change.isSynthetic ? node.flatMap(session.dragged) : nil))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            "\(change.path.last ?? ""), \(isGrowth ? "grew by" : "shrank by") \(change.amount.formattedSize), \(detail)"
        )
    }

    /// Only if it's still the item that was compared.
    private var node: NodeID? {
        guard let node = row.node, let snapshot = session.snapshot, let scan = session.changes.result?.scan,
              snapshot.isCurrent(node, from: scan)
        else { return nil }
        return node
    }

    private var icon: Image {
        if let node { return Image(nsImage: ItemIcon.image(for: node, in: tree)) }
        return Image(nsImage: ItemIcon.generic(named: row.change.path.last ?? "", isFolder: row.change.isFolder))
    }

    private var location: String {
        if row.change.isSynthetic {
            return row.change.path.last == VolumeScan.systemName
                ? "The system itself" : "Snapshots, items in the Trash since the scan, and other hidden space"
        }
        return ([session.name] + row.change.path.dropLast().map { $0.replacing(":", with: "/") })
            .joined(separator: " › ")
    }

    private var detail: String {
        let change = row.change
        if change.isOnlyInOne {
            // Small things aren't remembered, so one that shrank a lot can still be there.
            if isGrowth { return "new" }
            return row.node == nil ? "gone" : "now tiny"
        }
        return "\(change.before.formattedSize) → \(change.after.formattedSize)"
    }
}
