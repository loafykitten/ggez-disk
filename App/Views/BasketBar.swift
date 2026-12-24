import DiskKit
import FileOps
import SwiftUI

/// Floats over the bottom of the window: a hint while empty, the collected items otherwise.
struct BasketBar: View {
    @Environment(AppModel.self) private var model
    @State private var isTargeted = false

    private var basket: Basket {
        model.basket
    }

    var body: some View {
        @Bindable var basket = model.basket
        HStack(spacing: 14) {
            if basket.items.isEmpty { hint } else { contents }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, basket.items.isEmpty ? 8 : 10)
        .glassEffect(isTargeted ? .regular.tint(.accentColor.opacity(0.35)) : .regular, in: .capsule)
        .dropDestination(for: DraggedItem.self) { items, _ in
            for item in items {
                let session = model.sessions[item.target]
                guard let session, session.snapshot?.isCurrent(item.node, from: item.scan) == true else { continue }
                basket.add([item.node], from: session)
            }
            return !items.isEmpty
        } isTargeted: { isTargeted = $0 }
        // Above the bar rather than in it, so the chart doesn't move when a notice comes and goes.
        .overlay(alignment: .top) { notice.fixedSize().offset(y: -46) }
        .padding(.bottom, 14)
        .animation(.smooth(duration: 0.25), value: basket.items)
        .animation(.smooth(duration: 0.25), value: basket.refusalNotice)
    }

    @ViewBuilder private var notice: some View {
        if let notice = basket.refusalNotice {
            HStack(spacing: 8) {
                Image(systemName: "hand.raised").foregroundStyle(.orange)
                Text(notice)
            }
            .font(.callout)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
            .transition(.opacity.combined(with: .offset(y: 8)))
            .task(id: notice) {
                try? await Task.sleep(for: .seconds(5))
                if !Task.isCancelled { basket.refusalNotice = nil }
            }
        }
    }

    private var hint: some View {
        Label("Drag items here to collect them, or press ⌘⌫", systemImage: "basket")
            .font(.callout).foregroundStyle(.secondary)
    }

    @ViewBuilder private var contents: some View {
        @Bindable var basket = model.basket
        Button {
            basket.isExpanded.toggle()
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "basket.fill").font(.title3).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(basket.items.count.counted("item") + " · " + basket.totalSize.formattedSize)
                        .fontWeight(.medium).monospacedDigit()
                    Text(FreedText.short(basket.estimate)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Image(systemName: "chevron.up").font(.caption).foregroundStyle(.secondary)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Show what's in the Basket")
        .popover(isPresented: $basket.isExpanded, arrowEdge: .top) { BasketContents() }

        Button("Move…") { basket.chooseDestination() }
            .buttonStyle(.glass)
            .help("Move these to another drive or folder")
        Button("Move to Trash") { basket.moveToTrash() }
            .buttonStyle(.glassProminent)
        Menu {
            Button("Delete Permanently…", systemImage: "trash.slash", role: .destructive) { basket.prepareDeletion() }
            Divider()
            Button("Empty the Basket", systemImage: "basket") { basket.empty() }
        } label: {
            Image(systemName: "ellipsis")
        }
        .menuIndicator(.hidden)
        .buttonStyle(.glass)
        .fixedSize()
        .accessibilityLabel("More")
    }
}

enum FreedText {
    static func short(_ estimate: FreedEstimate) -> String {
        if estimate.isApproximate { return "Frees up to about \(estimate.atMost.formattedSize)" }
        if estimate.isPrecise { return "Frees \(estimate.atLeast.formattedSize)" }
        return "Frees at least \(estimate.atLeast.formattedSize)"
    }

    /// Why the number is lower than the size of the items, if it is.
    static func reason(_ estimate: FreedEstimate) -> String? {
        var parts: [String] = []
        if !estimate.isPrecise, !estimate.isApproximate {
            parts.append("Between \(estimate.atLeast.formattedSize) and \(estimate.atMost.formattedSize) comes back.")
        }
        if estimate.hasOutsideLinks {
            parts.append("Some files are also linked from other places, which keeps them on the drive.")
        }
        if estimate.sharesStorage {
            parts.append("Some files share storage with copies elsewhere, and that part stays in use.")
        }
        if estimate.isApproximate {
            parts.append("This drive doesn't say how much each file shares with others.")
        }
        if estimate.hasUnreadable {
            parts.append("Some folders inside couldn't be read, so there may be more.")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}

private struct BasketContents: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let basket = model.basket
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(basket.items) { item in
                        row(item)
                    }
                }
                .padding(.vertical, 8)
            }
            .frame(maxHeight: 280)
            .scrollBounceBehavior(.basedOnSize)
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(FreedText.short(basket.estimate)).fontWeight(.medium)
                if let reason = FreedText.reason(basket.estimate) {
                    Text(reason).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
        }
        .frame(width: 400)
    }

    private func row(_ item: Basket.Item) -> some View {
        HStack(spacing: 10) {
            if let tree = model.basket.currentTree(for: item) {
                Image(nsImage: ItemIcon.image(for: item.node, in: tree)).resizable().frame(width: 20, height: 20)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(item.name).lineLimit(1).truncationMode(.middle)
                Text((item.location as NSString).deletingLastPathComponent)
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            }
            Spacer()
            Text(item.size.formattedSize).monospacedDigit().foregroundStyle(.secondary)
            Button("Remove \(item.name) from the Basket", systemImage: "xmark.circle.fill") {
                model.basket.remove([item])
            }
            .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
    }
}

/// Confirmations, progress and results for the Basket.
struct BasketSheets: ViewModifier {
    @Environment(AppModel.self) private var model

    func body(content: Content) -> some View {
        @Bindable var basket = model.basket
        content
            .sheet(item: $basket.deletionPlan) { DeletionSheet(plan: $0) }
            .sheet(item: $basket.movePlan) { MoveSheet(plan: $0) }
            .sheet(item: $basket.report) { ReportSheet(report: $0) }
            .sheet(isPresented: .constant(basket.isBusy)) { WorkSheet() }
    }
}

extension DeletionPlan: @retroactive Identifiable {
    public var id: String {
        items.map(\.item.path).joined()
    }
}

extension MovePlan: @retroactive Identifiable {
    public var id: String {
        destination + items.map(\.item.path).joined()
    }
}

private struct ProblemList: View {
    var problems: [Basket.Report.Problem]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                ForEach(problems) { problem in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(problem.name).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
                            Text(problem.message).foregroundStyle(.secondary).fixedSize(
                                horizontal: false,
                                vertical: true
                            )
                        }
                        Spacer(minLength: 4)
                        Button("Show in Finder", systemImage: "magnifyingglass") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: problem.path)])
                        }
                        .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .frame(maxHeight: 180)
        .scrollBounceBehavior(.basedOnSize)
        .fixedSize(horizontal: false, vertical: problems.count < 4)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
    }
}

private struct DeletionSheet: View {
    @Environment(AppModel.self) private var model
    let plan: DeletionPlan

    var body: some View {
        let title = plan.items.count == 1 ? "“\(plan.items[0].item.name)”" : plan.items.count.counted("item")
        SheetLayout(symbol: "trash.slash", tint: .red, title: "Delete \(title) permanently?") {
            Text("This removes \(plan.itemCount.counted("file or folder", "files and folders")). "
                + "It can't be undone, and nothing goes to the Trash.")
            Text(FreedText.short(model.basket.estimate)).fontWeight(.medium)
            if !plan.problems.isEmpty {
                Text("These will be left alone:")
                ProblemList(problems: plan.problems.compactMap(Basket.Report.Problem.init))
            }
        } buttons: {
            // Return cancels: deleting has to be a deliberate click.
            Button("Cancel") { model.basket.deletionPlan = nil }.keyboardShortcut(.defaultAction)
            Button("Delete Permanently", role: .destructive) { model.basket.confirmDeletion(plan) }
                .buttonStyle(.borderedProminent).tint(.red)
        }
    }
}

private struct MoveSheet: View {
    @Environment(AppModel.self) private var model
    let plan: MovePlan

    /// A warning when shared storage means much less comes back than has to be copied.
    private var lowGain: String? {
        guard let estimate = model.basket.moveEstimate, estimate.sharesStorage || estimate.hasOutsideLinks,
              Double(estimate.atMost) < Double(plan.spaceNeeded) * 0.7
        else { return nil }
        let freed = if estimate.isPrecise {
            "only about \(estimate.atMost.formattedSize)"
        } else if estimate.isApproximate {
            "\(estimate.atMost.formattedSize) at most"
        } else {
            "between \(estimate.atLeast.formattedSize) and \(estimate.atMost.formattedSize)"
        }
        return "This frees \(freed) here, because these files share storage with other copies on the drive. "
            + "The new copy takes up to \(plan.spaceNeeded.formattedSize)."
    }

    var body: some View {
        let title = plan.items.count == 1 ? "“\(plan.items[0].item.name)”" : plan.items.count.counted("item")
        let folder = PathMapper.system.finderPath(plan.destination)
        SheetLayout(symbol: "arrow.right.doc.on.clipboard", tint: .accentColor, title: "Move \(title)?") {
            Text("To \(folder)").lineLimit(2).truncationMode(.middle)
            if plan.copiedCount > 0 {
                Text("GGEZ System copies \(plan.bytesToCopy.formattedSize), checks every file, and then puts "
                    + "the originals in the Trash. Empty the Trash when you're happy with the copies.")
            }
            if plan.renamedCount > 0 {
                Text(plan.copiedCount > 0
                    ? "\(plan.renamedCount.counted("item is", "items are")) already on that drive, so moving them frees no space."
                    : "This is on the same drive, so moving doesn't free any space.")
            }
            if let lowGain {
                Label(lowGain, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            ForEach(plan.warnings, id: \.self) { warning in
                Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            if !plan.problems.isEmpty {
                Text("These will be left alone:")
                ProblemList(problems: plan.problems.compactMap(Basket.Report.Problem.init))
            }
        } buttons: {
            Button("Cancel") { model.basket.movePlan = nil }.keyboardShortcut(.cancelAction)
            Button("Move") { model.basket.confirmMove(plan) }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}

private struct ReportSheet: View {
    @Environment(AppModel.self) private var model
    let report: Basket.Report

    var body: some View {
        SheetLayout(
            symbol: report.isSuccess ? "checkmark.circle" : "exclamationmark.triangle",
            tint: report.isSuccess ? .green : .orange, title: report.title
        ) {
            if !report.detail.isEmpty { Text(report.detail) }
            if !report.problems.isEmpty { ProblemList(problems: report.problems) }
        } buttons: {
            Button("Done") { model.basket.report = nil }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
        }
    }
}

private struct WorkSheet: View {
    @Environment(AppModel.self) private var model
    @State private var isCancelling = false

    var body: some View {
        let progress = model.basket.progress
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            if let fraction = progress.fraction {
                ProgressView(value: fraction)
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            HStack {
                Text(progress.name).lineLimit(1).truncationMode(.middle)
                Spacer()
                if progress.bytesTotal > 0 {
                    // Each byte is written once and read back once.
                    Text("\((progress.bytesDone / 2).formattedSize) of \((progress.bytesTotal / 2).formattedSize)")
                        .monospacedDigit()
                }
            }
            .font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(isCancelling ? "Stopping…" : "Cancel") {
                    isCancelling = true
                    model.basket.cancel()
                }
                .disabled(isCancelling).keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 420)
        .interactiveDismissDisabled()
    }

    private var title: String {
        switch model.basket.work {
        case let .planning(text), let .running(text): text + "…"
        case nil: "Finishing…"
        }
    }
}

struct SheetLayout<Content: View, Buttons: View>: View {
    var symbol: String
    var tint: Color
    var title: String
    @ViewBuilder var content: Content
    @ViewBuilder var buttons: Buttons

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol).font(.system(size: 30)).foregroundStyle(tint).frame(width: 40)
            VStack(alignment: .leading, spacing: 10) {
                Text(title).font(.title3.weight(.semibold)).fixedSize(horizontal: false, vertical: true)
                Group { content }.fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    buttons
                }
                .controlSize(.large)
                .padding(.top, 8)
            }
        }
        .padding(22)
        .frame(width: 460)
    }
}
