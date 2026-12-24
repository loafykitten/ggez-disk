import SwiftUI

@main
struct GGEZDiskApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("GGEZ Disk", id: "main") {
            ContentView().environment(model)
        }
        .defaultSize(width: 1180, height: 760)
        .commands { AppCommands(model: model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Scan a Folder…") { model.chooseFolder() }.keyboardShortcut("o")
        }
        CommandMenu("Go") {
            let session = model.currentSession
            Button("Back") { session?.goBack() }
                .keyboardShortcut("[").disabled(session?.backStack.isEmpty != false)
            Button("Forward") { session?.goForward() }
                .keyboardShortcut("]").disabled(session?.forwardStack.isEmpty != false)
            Button("Enclosing Folder") { session?.goUp() }
                .keyboardShortcut(.upArrow).disabled(session?.canGoUp != true)
        }
        CommandMenu("Scan") {
            let session = model.selection.map { model.session(for: $0) }
            Button(session?.tree == nil ? "Scan" : "Scan Again") { session?.startScan() }
                .keyboardShortcut("r").disabled(session == nil || session?.isScanning == true)
            Button("Stop Scanning") { session?.cancelScan() }
                .keyboardShortcut(".").disabled(session?.isScanning != true)
        }
    }
}
