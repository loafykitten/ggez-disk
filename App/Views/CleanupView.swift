import DiskKit
import SwiftUI

/// Things that often take up space, with what happens if they're removed.
struct CleanupView: View {
    let session: ScanSession
    let tree: FileTree

    var body: some View {
        if let ideas = session.ideas {
            if ideas.isEmpty {
                ContentUnavailableView(
                    "No ideas for this one", systemImage: "sparkles",
                    description: Text(
                        "Nothing here matches the usual places space gets used up. Largest may help more."
                    )
                )
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 26) {
                        ForEach(CleanupIdea.Safety.allCases, id: \.self) { safety in
                            section(safety, ideas.filter { $0.safety == safety })
                        }
                    }
                    .frame(maxWidth: 780)
                    .padding(.horizontal, 28).padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func section(_ safety: CleanupIdea.Safety, _ ideas: [CleanupIdea]) -> some View {
        if !ideas.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(safety.color).frame(width: 9, height: 9)
                    Text(safety.title).font(.title3.weight(.semibold))
                    Text(safety.subtitle).font(.callout).foregroundStyle(.secondary)
                }
                ForEach(ideas) { IdeaCard(session: session, tree: tree, idea: $0) }
            }
        }
    }
}

private extension CleanupIdea.Safety {
    var title: String {
        switch self {
        case .rebuildsItself: "Rebuilds itself"
        case .replaceable: "Can be replaced"
        case .lookFirst: "Look before you remove"
        case .information: "Good to know"
        }
    }

    var subtitle: String {
        switch self {
        case .rebuildsItself: "Apps make these again when they need them"
        case .replaceable: "You can download or build these again"
        case .lookFirst: "These may be the only copy"
        case .information: "Handled somewhere else"
        }
    }

    var color: Color {
        switch self {
        case .rebuildsItself: .green
        case .replaceable: .blue
        case .lookFirst: .orange
        case .information: .gray
        }
    }
}

private struct IdeaCard: View {
    @Environment(AppModel.self) private var model
    let session: ScanSession
    let tree: FileTree
    let idea: CleanupIdea
    @State private var isExpanded = false
    @State private var showsAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: idea.symbol).font(.title2).foregroundStyle(.secondary).frame(width: 32, height: 28)
                VStack(alignment: .leading, spacing: 4) {
                    Text(idea.title).font(.headline)
                    Text(idea.explanation).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                Text(idea.size.formattedSize)
                    .font(.system(.title3, design: .rounded, weight: .semibold)).monospacedDigit()
            }
            HStack(spacing: 10) {
                Button {
                    withAnimation(.smooth(duration: 0.2)) { isExpanded.toggle() }
                } label: {
                    Label(
                        isExpanded ? "Hide items" : "Show \(idea.nodes.count.counted("item"))",
                        systemImage: isExpanded ? "chevron.up" : "chevron.down"
                    )
                }
                .buttonStyle(.borderless)
                Spacer()
                action
            }
            .padding(.leading, 46)
            if isExpanded { items }
        }
        .padding(16)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 14))
    }

    private var isCollectable: Bool {
        idea.safety != .information
    }

    @ViewBuilder private var action: some View {
        if idea.id == "trash" {
            Button("Open Trash") { TrashReminder.openTrash() }
        } else if idea.safety != .information {
            let left = idea.nodes.filter { !model.basket.contains($0, in: session) }
            Button(left.isEmpty ? "In the Basket" : idea.nodes.count == 1 ? "Add to Basket" : "Add All to Basket") {
                model.basket.add(left, from: session)
            }
            .disabled(left.isEmpty)
        }
    }

    private var items: some View {
        VStack(spacing: 0) {
            ForEach(showsAll ? idea.nodes : Array(idea.nodes.prefix(12)), id: \.self) { node in
                FlatItemRow(session: session, tree: tree, node: node, isCollectable: isCollectable)
                    .contextMenu {
                        ItemMenu(
                            session: session, tree: tree, nodes: [node], quickLook: .constant(nil),
                            isCollectable: isCollectable
                        )
                    }
                    .onTapGesture(count: 2) { session.reveal(node) }
            }
            if !showsAll, idea.nodes.count > 12 {
                Button("Show all \(idea.nodes.count.formatted())") { showsAll = true }
                    .buttonStyle(.link).padding(.top, 6)
            }
        }
        .padding(.leading, 46)
    }
}
