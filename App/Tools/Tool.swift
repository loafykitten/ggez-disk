import SwiftUI

/// Everything besides the disk tools. Each one answers a question.
nonisolated enum Tool: String, CaseIterable, Identifiable {
    case using, recorder, startup, changes, performance, crashes, drives, permissions, apps, archives

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .using: "What's Using It"
        case .recorder: "Recorder"
        case .startup: "Startup Items"
        case .changes: "What Changed"
        case .performance: "Performance"
        case .crashes: "Crashes"
        case .drives: "Drive Health"
        case .permissions: "Permissions"
        case .apps: "Apps"
        case .archives: "Archives"
        }
    }

    var question: String {
        switch self {
        case .using: "What's holding a drive, space, a port, or keeping this Mac awake?"
        case .recorder: "What did that install or build just do?"
        case .startup: "What starts by itself?"
        case .changes: "It worked last week. What happened since?"
        case .performance: "Why is it slow or hot?"
        case .crashes: "What keeps crashing?"
        case .drives: "Are the drives and backups in good shape?"
        case .permissions: "What is each app allowed to do?"
        case .apps: "How big is it really, and will it run on the next macOS?"
        case .archives: "Is that old copy still intact?"
        }
    }

    var symbol: String {
        switch self {
        case .using: "hand.raised"
        case .recorder: "record.circle"
        case .startup: "power"
        case .changes: "clock.arrow.trianglehead.counterclockwise.rotate.90"
        case .performance: "gauge.with.dots.needle.50percent"
        case .crashes: "exclamationmark.triangle"
        case .drives: "stethoscope"
        case .permissions: "checkmark.shield"
        case .apps: "square.grid.2x2"
        case .archives: "archivebox"
        }
    }
}

struct ToolView: View {
    @Environment(AppModel.self) private var model
    let tool: Tool

    var body: some View {
        VStack(spacing: 0) {
            if LaunchOptions.current.isDemo {
                Banner(symbol: "testtube.2", tint: .purple, text: "Test mode: everything here is made up.")
            } else if LaunchOptions.current.isTestMode {
                Banner(symbol: "testtube.2", tint: .purple, text: "Test mode: nothing on this Mac can be changed.")
            }
            page.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(tool.title)
    }

    @ViewBuilder private var page: some View {
        let system = model.system
        switch tool {
        case .using: UsingView(model: system.using)
        case .recorder: RecorderView(model: system.recorder)
        case .startup: StartupView(model: system.startup)
        case .changes: TimelineView(model: system.timeline)
        case .performance: PerformanceView(model: system.performance)
        case .crashes: CrashesView(model: system.crashes)
        case .drives: DriveHealthView(model: system.drives)
        case .permissions: PermissionsView(model: system.permissions)
        case .apps: AppsView(model: system.apps)
        case .archives: ArchivesView(model: system.archives)
        }
    }
}
