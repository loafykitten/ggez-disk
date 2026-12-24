import DiskKit
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.destination) {
            Section("Drives") {
                ForEach(model.volumes) { volume in
                    DriveRow(volume: volume, session: model.sessions[.volume(volume.mountPath)])
                        .tag(Destination.disk(.volume(volume.mountPath)))
                }
                ForEach(model.disconnected) { target in
                    Label {
                        VStack(alignment: .leading) {
                            Text(model.sessions[target]?.name ?? target.path)
                            Text("Disconnected").font(.caption).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "externaldrive.badge.xmark")
                    }
                    .foregroundStyle(.secondary)
                    .tag(Destination.disk(target))
                }
            }
            Section("Folders") {
                ForEach(model.folders) { target in
                    FolderRow(target: target, session: model.sessions[target])
                        .tag(Destination.disk(target))
                        .contextMenu {
                            Button("Remove from Sidebar") { model.forgetFolder(target) }
                        }
                }
                Button {
                    model.chooseFolder()
                } label: {
                    Label("Scan a Folder…", systemImage: "plus")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            Section("Tools") {
                ForEach(Tool.allCases) { tool in
                    Label(tool.title, systemImage: tool.symbol)
                        .badge(tool == .recorder && model.system.recorder.isRecording ? Text("●") : nil)
                        .tag(Destination.tool(tool))
                        .help(tool.question)
                }
            }
        }
        .listStyle(.sidebar)
        .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 320)
    }
}

private struct DriveRow: View {
    let volume: Volume
    let session: ScanSession?

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.title2).foregroundStyle(.secondary).frame(width: 26)
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(volume.name).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    ScanBadge(session: session)
                }
                CapacityBar(volume: volume)
                Text("\(volume.available.formattedSize) free").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
        .help("\(volume.name): \(volume.format)")
    }

    private var symbol: String {
        switch volume.kind {
        case .startup, .internal: "internaldrive"
        case .external: "externaldrive"
        case .network: "externaldrive.connected.to.line.below"
        case .diskImage: "opticaldiscdrive"
        }
    }
}

private struct FolderRow: View {
    let target: ScanTarget
    let session: ScanSession?

    var body: some View {
        HStack {
            Label(session?.name ?? (target.path as NSString).lastPathComponent, systemImage: "folder")
            Spacer(minLength: 0)
            ScanBadge(session: session)
        }
        .help(target.path)
    }
}

private struct ScanBadge: View {
    let session: ScanSession?

    var body: some View {
        switch session?.phase {
        case .scanning: ProgressView().controlSize(.mini)
        case .finished: Image(systemName: "checkmark.circle.fill").font(.caption).foregroundStyle(.tertiary)
            .accessibilityLabel("Scanned")
        default: EmptyView()
        }
    }
}
