import AppKit
import Charts
import ProcessKit
import SwiftUI
import SystemActions

/// The top of every tool: the question it answers, and its controls.
struct ToolHeader<Controls: View>: View {
    let tool: Tool
    var note: String?
    @ViewBuilder var controls: Controls

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            // Not `fixedSize`: asked how narrow it can get, that answers with one letter per line, and
            // the window grows to that height.
            VStack(alignment: .leading, spacing: 3) {
                Text(tool.question).font(.title3.weight(.semibold)).lineLimit(2)
                if let note { Text(note).font(.callout).foregroundStyle(.secondary).lineLimit(2) }
            }
            Spacer(minLength: 8)
            controls
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }
}

struct RefreshButton: View {
    let isLoading: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // Keeps its size, so nothing jumps.
            Label("Refresh", systemImage: "arrow.clockwise").labelStyle(.iconOnly).opacity(isLoading ? 0 : 1)
                .overlay { if isLoading { ProgressView().controlSize(.small) } }
        }
        .disabled(isLoading)
        .help("Look again")
        .accessibilityLabel(isLoading ? "Looking" : "Look again")
    }
}

/// Says what can't be seen without the helper, and offers it.
struct HelperHint: View {
    @Environment(AppModel.self) private var model
    let text: String

    var body: some View {
        if model.system.helper.isOffered {
            Banner(symbol: "eye.slash", text: text) {
                Button("Set Up Helper…") { model.system.helper.isSheetShown = true }
            }
        }
    }
}

struct Loading: View {
    var text: String?

    var body: some View {
        VStack(spacing: 12) {
            ProgressView()
            if let text { Text(text).foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct EmptyResult: View {
    let title: String
    let symbol: String
    let text: String

    var body: some View {
        ContentUnavailableView(title, systemImage: symbol, description: Text(text))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A scrolling column of cards, as wide as is comfortable to read.
struct CardColumn<Content: View>: View {
    var maxWidth: CGFloat = 820
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) { content }
                .frame(maxWidth: maxWidth)
                .padding(.horizontal, 20).padding(.top, 6).padding(.bottom, 24)
                .frame(maxWidth: .infinity)
        }
    }
}

struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 14))
    }
}

extension View {
    func card() -> some View {
        modifier(CardBackground())
    }
}

/// One number with its name.
struct StatTile: View {
    let title: String
    let value: String
    var detail: String?
    var tint: Color?
    var symbol: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).foregroundStyle(tint ?? .secondary) }
                Text(title).foregroundStyle(.secondary)
            }
            .font(.callout)
            Text(value).font(.system(.title2, design: .rounded, weight: .semibold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
            Text(detail ?? " ").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }
}

/// A short remark about an item. Always a word, never only a colour.
struct Tag: View {
    @Environment(\.backgroundProminence) private var background
    let text: String
    var symbol: String?
    var tint: Color = .secondary

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 7).padding(.vertical, 2)
        .foregroundStyle(style)
        .background(background == .increased ? .white.opacity(0.22) : tint.opacity(0.14), in: .capsule)
        .fixedSize()
    }

    /// Colours can't be read on a selected row.
    private var style: AnyShapeStyle {
        if background == .increased { return AnyShapeStyle(.white) }
        return tint == .secondary ? AnyShapeStyle(.secondary) : AnyShapeStyle(tint)
    }
}

extension View {
    /// Reports the place in a chart that the pointer is over.
    func chartHover(_ value: Binding<(some Plottable)?>) -> some View {
        chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(.rect)
                    .onContinuousHover { phase in
                        switch phase {
                        case let .active(place):
                            guard let frame = proxy.plotFrame else { return }
                            value.wrappedValue = proxy.value(atX: place.x - geometry[frame].minX)
                        case .ended: value.wrappedValue = nil
                        }
                    }
            }
        }
    }
}

/// Icons of apps and files by their place. Remembered, because asking for one reads the drive.
enum PathIcon {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 600
        return cache
    }()

    static func image(_ path: String) -> NSImage {
        if let image = cache.object(forKey: path as NSString) { return image }
        let image = if FileManager.default.fileExists(atPath: path) {
            NSWorkspace.shared.icon(forFile: path)
        } else if path.hasSuffix(".app") {
            NSWorkspace.shared.icon(for: .applicationBundle)
        } else {
            NSWorkspace.shared
                .icon(for: path.isEmpty ? .unixExecutable : (path as NSString).pathExtension.isEmpty ? .folder : .data)
        }
        cache.setObject(image, forKey: path as NSString)
        return image
    }

    /// For a program: its app's icon if it has one.
    static func image(of process: RunningProcess) -> NSImage {
        if let app = process.appPath { return image(app) }
        let key = "tool" as NSString
        if let known = cache.object(forKey: key) { return known }
        let made = NSWorkspace.shared.icon(for: .unixExecutable)
        cache.setObject(made, forKey: key)
        return made
    }
}

struct IconView: View {
    let image: NSImage
    var size: CGFloat = 28

    var body: some View {
        Image(nsImage: image).resizable().frame(width: size, height: size).accessibilityHidden(true)
    }
}

/// A path with the home folder shortened, cut in the middle if there's no room.
struct PathText: View {
    let path: String

    var body: some View {
        Text(path.shortenedPath).lineLimit(1).truncationMode(.middle).help(path)
    }
}

nonisolated extension String {
    var shortenedPath: String {
        let home = NSHomeDirectory()
        if self == home { return "~" }
        return hasPrefix(home + "/") ? "~" + dropFirst(home.count) : self
    }
}

func showInFinder(_ path: String) {
    NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)])
}

struct PathMenu: View {
    let path: String

    var body: some View {
        Button("Show in Finder", systemImage: "finder") { showInFinder(path) }
        Button("Copy Path", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(path, forType: .string)
        }
    }
}

/// Asks before a program is told to quit, and says exactly which one.
struct QuitButton: View {
    @Environment(AppModel.self) private var model
    let processes: [RunningProcess]
    let onDone: (String?) -> Void
    @State private var target: SystemActions.QuitTarget?

    var body: some View {
        if processes.contains(where: SystemActions.canQuit) {
            Button("Quit…") {
                // Looked up now, so the question is about what's running now.
                target = SystemActions.quitTarget(for: processes)
                if target == nil { onDone("There's nothing here that can be asked to quit.") }
            }
            .confirmationDialog(
                title, isPresented: Binding(get: { target != nil }, set: { if !$0 { target = nil } }),
                presenting: target
            ) { target in
                Button(target.isApp ? "Quit" : "Stop") { quit(target) }
            } message: { target in
                Text(target.isApp
                    ? "The app can still ask you to save."
                    : "It stops at once, and may lose what it was doing.")
            }
        }
    }

    private var title: String {
        guard let target else { return "" }
        return target.isApp ? "Ask “\(target.name)” to quit?" : "Stop “\(target.name)”?"
    }

    private func quit(_ target: SystemActions.QuitTarget) {
        do throws(ActionError) {
            for process in target.processes {
                try model.system.actions.quit(process)
            }
            onDone(nil)
        } catch {
            onDone(error.message)
        }
    }
}

struct HelperSheet: View {
    @Bindable var helper: HelperModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "wrench.and.screwdriver").font(.system(size: 42)).foregroundStyle(.tint).padding(.top, 8)
            Text(title).font(.title2.weight(.semibold))
            Text(
                "Your Mac hides system processes from ordinary apps. A small helper with administrator rights fills in "
                    + "what's missing, such as who keeps a drive busy and which program wrote a file."
            )
            .multilineTextAlignment(.center).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                Label(
                    "It only knows a fixed list of jobs, and can't run other commands",
                    systemImage: "list.bullet.rectangle"
                )
                Label("It never moves, trashes or deletes your files", systemImage: "folder.badge.minus")
                Label("It runs only while GGEZ System needs it", systemImage: "moon.zzz")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if case let .silent(text) = helper.state { Text(text).font(.callout).foregroundStyle(.orange) }
            if case let .unavailable(text) = helper.state { Text(text).font(.callout).foregroundStyle(.secondary) }
            if let problem = helper.problem {
                Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button(helper.isReady ? "Done" : "Not Now") { dismiss() }.keyboardShortcut(.cancelAction)
                if helper.isReady {
                    Button("Remove Helper…", role: .destructive) { Task { await helper.remove() } }
                } else if helper.isOffered {
                    Button(helper.state == .outdated ? "Update…" : "Set Up…") {
                        Task {
                            await helper.install()
                            if helper.isReady { dismiss() }
                        }
                    }
                    .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
                }
            }
            .controlSize(.large).disabled(helper.isWorking)
            if !helper.isReady, helper.isOffered {
                Text("macOS asks for your password once.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(30).frame(width: 480)
    }

    private var title: String {
        switch helper.state {
        case .ready: "The helper is ready"
        case .outdated: "The helper needs an update"
        default: "See the whole picture"
        }
    }
}
