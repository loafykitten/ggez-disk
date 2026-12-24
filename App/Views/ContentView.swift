import DiskKit
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
        } detail: {
            if let target = model.selection {
                let session = model.session(for: target)
                TargetView(session: session).id(target)
                    .modifier(SearchField(session: session))
            } else if case let .tool(tool) = model.destination {
                ToolView(tool: tool).id(tool)
            } else {
                ContentUnavailableView("Choose a drive or a tool", systemImage: "internaldrive")
            }
        }
        .toolbar { toolbar }
        .modifier(BasketSheets())
        .sheet(isPresented: $model.showsAccessGuide) { AccessGuide() }
        .sheet(isPresented: Bindable(model.system.helper).isSheetShown) { HelperSheet(helper: model.system.helper) }
        .frame(minWidth: 900, minHeight: 600)
        .background(WindowPlacer())
        .preferredColorScheme(forcedScheme)
        .task { model.start() }
    }

    private var forcedScheme: ColorScheme? {
        switch LaunchOptions.current.appearance {
        case "light": .light
        case "dark": .dark
        default: nil
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        let session = model.currentSession
        let isReady = session?.tree != nil && session?.isScanning == false
        if session != nil {
            ToolbarItemGroup(placement: .navigation) {
                Button("Back", systemImage: "chevron.left") { session?.goBack() }
                    .disabled(session?.isBrowsing != true || session?.backStack.isEmpty != false)
                Button("Forward", systemImage: "chevron.right") { session?.goForward() }
                    .disabled(session?.isBrowsing != true || session?.forwardStack.isEmpty != false)
            }
        }
        if let session, isReady {
            ToolbarItem(placement: .principal) {
                @Bindable var session = session
                Picker("View", selection: $session.tab) {
                    ForEach(ScanSession.Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
            }
            ToolbarItem(placement: .primaryAction) {
                if session.isRescanning {
                    Button {
                        session.cancelScan()
                    } label: {
                        ProgressView().controlSize(.small)
                    }
                    .help("Rescanning. Click to stop.")
                    .accessibilityLabel("Stop rescanning")
                } else {
                    Button("Scan Again", systemImage: "arrow.clockwise") { session.startScan() }
                        .help("Scan again")
                        .disabled(!model.isConnected(session.target))
                }
            }
        }
    }
}

/// Search only makes sense once there are results.
private struct SearchField: ViewModifier {
    @Bindable var session: ScanSession

    func body(content: Content) -> some View {
        if session.tree != nil, !session.isScanning {
            content.searchable(
                text: $session.searchText, isPresented: $session.isSearching, placement: .toolbar,
                prompt: "Search this scan"
            )
        } else {
            content
        }
    }
}

/// Moves the window to the display named with `--screen`.
private struct WindowPlacer: NSViewRepresentable {
    final class PlacingView: NSView {
        private var isPlaced = false

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard !isPlaced, let window, let screen = LaunchOptions.current.screen else { return }
            isPlaced = true
            Task { @MainActor in
                let area = screen.visibleFrame
                let wanted = LaunchOptions.current.windowSize ?? CGSize(width: 1240, height: 800)
                let size = NSSize(
                    width: min(wanted.width, area.width - 40),
                    height: min(wanted.height, area.height - 40)
                )
                window.setFrame(NSRect(
                    x: area.midX - size.width / 2, y: area.midY - size.height / 2, width: size.width,
                    height: size.height
                ), display: true)
            }
        }
    }

    func makeNSView(context _: Context) -> PlacingView {
        PlacingView()
    }

    func updateNSView(_: PlacingView, context _: Context) {}
}

struct AccessGuide: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "externaldrive.badge.checkmark")
                .font(.system(size: 46)).foregroundStyle(.tint).padding(.top, 8)
            Text("Let GGEZ System see the whole drive").font(.title2.weight(.semibold))
            Text("macOS hides some folders, like Mail and app data, from every app until you allow it. "
                +
                "Without Full Disk Access, those folders are skipped, totals come up short, and some tools can't answer.")
                .multilineTextAlignment(.center).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 8) {
                Label("Click Open Settings", systemImage: "1.circle")
                Label("Turn on GGEZ System in the list", systemImage: "2.circle")
                Label("Choose Quit & Reopen if macOS asks", systemImage: "3.circle")
            }
            Label("Scans read names and sizes, not contents. Nothing leaves this Mac.", systemImage: "lock.shield")
                .font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Scan Without It") {
                    if !LaunchOptions.current.isTestMode {
                        UserDefaults.standard.set(true, forKey: "skippedAccessGuide")
                    }
                    model.showsAccessGuide = false
                }
                .keyboardShortcut(.cancelAction)
                Button("Open Settings") { FileAccess.openSettings() }
                    .buttonStyle(.glassProminent).keyboardShortcut(.defaultAction)
            }
            .controlSize(.large)
        }
        .padding(30)
        .frame(width: 460)
    }
}
