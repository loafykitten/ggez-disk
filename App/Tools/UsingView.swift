import DiskKit
import Observation
import ProcessKit
import SwiftUI
import SystemActions
import SystemKit

struct UsingView: View {
    @Environment(AppModel.self) private var model
    @Bindable var state: UsingModel

    init(model: UsingModel) {
        state = model
    }

    private var drives: [Volume] {
        model.volumes.filter { $0.kind != .startup && $0.mountPath.hasPrefix("/Volumes/") }
    }

    var body: some View {
        let using = state
        VStack(spacing: 0) {
            ToolHeader(tool: .using, note: note) {
                RefreshButton(isLoading: using.isLoading) { Task { await using.load() } }
            }
            HStack {
                Picker("Question", selection: $state.question) {
                    ForEach(UsingModel.Question.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                Spacer()
                controls
            }
            .padding(.horizontal, 20).padding(.bottom, 12)
            if let message = using.message {
                Banner(
                    symbol: "exclamationmark.circle",
                    tint: .orange,
                    text: message,
                    onDismiss: { using.message = nil }
                )
            }
            if using.hiddenProcesses > 0 {
                HelperHint(
                    text: "\(using.hiddenProcesses.counted("process", "processes")) of macOS and other accounts can't be seen."
                )
            }
            Divider()
            content
        }
        .task(id: LoadKey(
            question: using.question,
            drive: using.drive,
            choices: using.choices,
            hasHelper: model.system.helper.isReady
        )) {
            await using.load()
        }
        .onChange(
            of: DriveKey(
                drives: drives.map { DriveKey.Drive(mount: $0.mountPath, system: $0.fileSystem) },
                isEjecting: using.isEjecting
            ),
            initial: true
        ) { _, key in
            // While a drive is being ejected, the page stays with it.
            guard !key.isEjecting else { return }
            let present = key.drives.first { $0.mount == using.drive } ?? key.drives.first
            using.choose(present?.mount, system: present?.system)
        }
    }

    private struct DriveKey: Hashable {
        struct Drive: Hashable {
            var mount: String
            var system: FileSystemID
        }

        var drives: [Drive]
        var isEjecting: Bool
    }

    private struct LoadKey: Hashable {
        var question: UsingModel.Question
        var drive: String?
        var choices: Int
        var hasHelper: Bool
    }

    private var note: String {
        switch state.question {
        case .drive: "Programs with something open on a drive. That often keeps macOS from ejecting it."
        case .space: "Deleted files keep their space until every program that has them open lets go."
        case .port: "Programs waiting for connections. Useful when a server says its port is taken."
        case .sleep: "Programs that asked macOS to stay awake."
        }
    }

    @ViewBuilder private var controls: some View {
        switch state.question {
        case .drive:
            if !drives.isEmpty {
                Picker(
                    "Drive",
                    selection: Binding(
                        get: { state.drive },
                        set: { mount in
                            state.choose(mount, system: drives.first { $0.mountPath == mount }?.fileSystem)
                        }
                    )
                ) {
                    ForEach(drives) { Text($0.name).tag(String?.some($0.mountPath)) }
                }
                .labelsHidden().fixedSize().disabled(state.isEjecting)
                if let volume = drives.first(where: { $0.mountPath == state.drive }) {
                    Button("Eject", systemImage: "eject") { Task { await state.eject(volume) } }
                        .disabled(state.isEjecting)
                }
            }
        case .port:
            Toggle("UDP too", isOn: $state.showsUDP).toggleStyle(.checkbox).fixedSize()
            TextField("Port or name", text: $state.portFilter).textFieldStyle(.roundedBorder).frame(
                minWidth: 90,
                maxWidth: 150
            )
        case .space, .sleep: EmptyView()
        }
    }

    @ViewBuilder private var content: some View {
        switch state.question {
        case .drive: driveList
        case .space: spaceList
        case .port: portList
        case .sleep: sleepList
        }
    }

    // MARK: Drive

    @ViewBuilder private var driveList: some View {
        if drives.isEmpty {
            if let name = state.ejected {
                EmptyResult(title: "“\(name)” is ejected", symbol: "eject.circle", text: "You can unplug it now.")
            } else {
                EmptyResult(
                    title: "No other drives",
                    symbol: "externaldrive",
                    text: "Connect a drive to see what's using it."
                )
            }
        } else if let holders = state.holders[.drive] {
            if state.couldNotLook {
                EmptyResult(
                    title: "Couldn't look at this drive", symbol: "questionmark.circle",
                    text: "It may just have been disconnected, or it isn't answering."
                )
            } else if holders.isEmpty {
                EmptyResult(
                    title: "Nothing seems to be using it", symbol: "checkmark.circle",
                    text: state.hiddenProcesses == 0
                        ? "No program has anything open on this drive."
                        : "None of your own programs has anything open on this drive. Eject shows who macOS blames, if anyone."
                )
            } else {
                List(holders) { holder in
                    HolderRow(
                        holder: holder,
                        detail: Self.describe(holder.files),
                        isNamed: holder.processes.contains { $0.pid == state.namedBlocker }
                    ) { state.didQuit($0) } more: {
                        ForEach(Array(holder.files.prefix(12).enumerated()), id: \.offset) { _, file in
                            HStack {
                                PathText(path: file.path)
                                Spacer()
                                Text(Self.name(file.use)).foregroundStyle(.secondary)
                            }
                            .contextMenu { PathMenu(path: file.path) }
                        }
                        if holder.files
                            .count >
                            12 { Text("and \((holder.files.count - 12).formatted()) more").foregroundStyle(.secondary) }
                    }
                }
            }
        } else {
            Loading()
        }
    }

    private static func describe(_ files: [OpenFile]) -> String {
        let open = files.count { $0.use == .open || $0.use == .writing }
        var parts: [String] = []
        if open > 0 { parts.append("has \(open.counted("file")) open") }
        if files.contains(where: { $0.use == .workingFolder }) { parts.append("is working in a folder there") }
        if files.contains(where: { $0.use == .program }) { parts.append("runs from it") }
        return parts.formatted(.list(type: .and))
    }

    private static func name(_ use: OpenFile.Use) -> String {
        switch use {
        case .open: "open"
        case .writing: "open for writing"
        case .workingFolder: "working folder"
        case .program: "runs from here"
        }
    }

    // MARK: Deleted files

    @ViewBuilder private var spaceList: some View {
        if let holders = state.holders[.space] {
            if holders.isEmpty {
                EmptyResult(
                    title: "Nothing is held back",
                    symbol: "checkmark.circle",
                    text: state.hiddenProcesses == 0
                        ? "No deleted files are still taking up space."
                        : "None of your own programs holds on to deleted files."
                )
            } else {
                List(holders) { holder in
                    HolderRow(
                        holder: holder, detail: "\(holder.distinctFiles.counted("deleted file")) still open",
                        value: "up to \(holder.size.formattedSize)"
                    ) { state.didQuit($0) } more: {
                        Text(
                            "Quitting gives back up to \(holder.size.formattedSize). It can be less if other copies share the same storage."
                        )
                        .foregroundStyle(.secondary)
                        ForEach(Array(holder.files.prefix(8).enumerated()), id: \.offset) { _, file in
                            HStack {
                                PathText(path: file.path.isEmpty ? "Unnamed file" : file.path)
                                Spacer()
                                Text(file.allocated.formattedSize).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        } else {
            Loading()
        }
    }

    // MARK: Ports

    @ViewBuilder private var portList: some View {
        if state.holders[.port] == nil {
            Loading()
        } else if state.portRows.isEmpty {
            EmptyResult(
                title: state.portFilter.isEmpty ? "No open ports" : "Nothing on “\(state.portFilter)”",
                symbol: "network",
                text: state.hiddenProcesses == 0 ? "No program is waiting there." : "None of your own programs is waiting there."
            )
        } else {
            List(state.portRows) { row in
                PortRowView(
                    port: row.port, transport: row.transport, isLocalOnly: row.isLocalOnly,
                    addresses: row.addresses, name: row.holder.name,
                    process: row.process
                ) { state.didQuit($0) }
            }
        }
    }

    // MARK: Sleep

    @ViewBuilder private var sleepList: some View {
        if let blockers = state.blockers {
            if blockers.isEmpty {
                EmptyResult(
                    title: "Free to sleep",
                    symbol: "moon.zzz",
                    text: "No program is asking this Mac to stay awake."
                )
            } else {
                List(state.sleepGroups) { group in SleepRow(group: group.blockers) { state.didQuit($0) } }
            }
        } else {
            Loading()
        }
    }
}

/// An app, what it holds, and a way to look closer.
private struct HolderRow<More: View>: View {
    let holder: UsingModel.Holder
    let detail: String
    var value: String?
    var isNamed = false
    let onQuit: (String?) -> Void
    @ViewBuilder var more: More
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                if let process = holder.processes.first { IconView(process: process, size: 32) }
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Text(holder.name).fontWeight(.medium).lineLimit(1)
                        if isNamed { Tag(text: "Named by macOS", symbol: "hand.raised.fill", tint: .orange) }
                    }
                    Text(detail).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                if let value { Text(value).monospacedDigit().fixedSize() }
                QuitButton(processes: holder.processes, onDone: onQuit)
                DisclosureChevron(isExpanded: $isExpanded)
            }
            if isExpanded {
                VStack(alignment: .leading, spacing: 5) { more }.font(.callout).padding(.leading, 44).padding(
                    .bottom,
                    4
                )
            }
        }
        .padding(.vertical, 5)
    }
}

private struct PortRowView: View {
    @Environment(AppModel.self) private var model
    let port: UInt16
    let transport: ListeningPort.Transport
    let isLocalOnly: Bool
    let addresses: [String]
    let name: String
    let process: RunningProcess?
    let onQuit: (String?) -> Void
    @State private var details: ProcessDetails?
    @State private var isExpanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                // No thousands separator: it's a name, not an amount.
                Text(verbatim: "\(port)").font(.system(.title3, design: .rounded, weight: .semibold)).monospacedDigit()
                    .frame(width: 62, alignment: .trailing)
                if let process { IconView(process: process) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(name).fontWeight(.medium).lineLimit(1)
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                if transport == .udp { Tag(text: "UDP") }
                Tag(
                    text: isLocalOnly ? "This Mac only" : "Open to the network",
                    symbol: isLocalOnly ? "lock" : "network",
                    tint: isLocalOnly ? .secondary : .orange
                )
                .help(isLocalOnly ? "Only programs on this Mac can connect." :
                    "Other devices can connect, unless a firewall blocks them.")
                if let process { QuitButton(processes: [process], onDone: onQuit) }
                DisclosureChevron(isExpanded: $isExpanded)
            }
            if isExpanded, let process {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 5) {
                    line("Listens on", addresses.formatted(.list(type: .and)))
                    line("Program", process.path)
                    if let folder = details?.folder { line("Folder", folder) }
                    if let command = details?.arguments, !command.isEmpty { line(
                        "Command",
                        command.joined(separator: " ")
                    ) }
                    if let parents = details?.ancestors, !parents.isEmpty { line(
                        "Started by",
                        parents.joined(separator: " ← ")
                    ) }
                    line("Process", "\(process.pid)")
                }
                .font(.callout).padding(.leading, 74).padding(.bottom, 4).textSelection(.enabled)
            }
        }
        .padding(.vertical, 5)
        .task(id: process) {
            guard let process else { return }
            let found = await model.system.source.details(of: process)
            if !Task.isCancelled { details = found }
        }
    }

    private func line(_ title: String, _ value: String) -> some View {
        GridRow {
            Text(title).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(value.shortenedPath).lineLimit(3)
        }
    }

    /// For a development server, the folder says more than the name.
    private var subtitle: String {
        if let folder = details?.folder, folder != "/" { return "in " + folder.shortenedPath }
        return process?.path.shortenedPath ?? ""
    }
}

private struct SleepRow: View {
    let group: [UsingModel.Blocker]
    let onQuit: (String?) -> Void

    var body: some View {
        let process = group.first?.process
        let name = process?.displayName ?? "A process that already quit"
        HStack(alignment: .top, spacing: 12) {
            if let process { IconView(process: process, size: 32) }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(name).fontWeight(.medium).lineLimit(1)
                    if group.contains(where: { $0.blocker.effect == .display }) { Tag(
                        text: "Keeps the display on",
                        symbol: "sun.max"
                    ) }
                    if group.contains(where: { $0.blocker.effect == .system }) { Tag(
                        text: "Keeps the Mac awake",
                        symbol: "bolt"
                    ) }
                }
                ForEach(reasons, id: \.self) {
                    Text($0).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            if let since = group.compactMap(\.blocker.since).min() {
                Text("since \(since.formatted(.relative(presentation: .named)))").font(.callout)
                    .foregroundStyle(.secondary).fixedSize()
            }
            QuitButton(processes: Array(Set(group.compactMap(\.process))), onDone: onQuit)
        }
        .padding(.vertical, 6)
    }

    private var reasons: [String] {
        var seen: Set<String> = []
        return group.compactMap { entry in
            let reason = entry.blocker.reason
            // Sound devices come with technical names. That it's about sound is what matters.
            let text = reason.hasPrefix("com.apple.audio") ? "Using a sound device" : reason
            return seen.insert(text).inserted && !text.isEmpty ? text : nil
        }
    }
}
