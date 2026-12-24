import SwiftUI

@main
struct GGEZSystemApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    init() {
        // Otherwise macOS takes the value of a launch option for a file to open, and shows no window.
        UserDefaults.standard.register(defaults: ["NSTreatUnknownArgumentsAsOpen": "NO"])
    }

    var body: some Scene {
        Window("GGEZ System", id: "main") {
            ContentView().environment(model).onAppear {
                delegate.basket = model.basket
                delegate.system = model.system
            }
        }
        .defaultSize(width: 1180, height: 760)
        .commands { AppCommands(model: model) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Set by the app, so quitting can wait for a move or delete to reach a safe point.
    var basket: Basket?
    var system: SystemModel?

    func applicationWillTerminate(_: Notification) {
        system?.helper.disconnect()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let isMoving = basket?.isBusy == true, isReading = system?.archives.work != nil
        let isRecording = system.map { $0.recorder.phase != .idle } == true
        guard isMoving || isReading || isRecording else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = isMoving || isReading ? "GGEZ System is still working" : "A recording is still running"
        var texts: [String] = []
        if isMoving {
            texts.append("It can stop safely and quit. Finished items stay finished, and anything half-done is undone.")
        }
        if isReading {
            texts.append("The archive isn't read to the end. What was remembered or found earlier stays as it is.")
        }
        if isRecording { texts.append("What was recorded so far is lost.") }
        alert.informativeText = texts.joined(separator: "\n\n")
        alert.addButton(withTitle: isMoving || isReading ? "Keep Working" : "Keep Recording")
        alert.addButton(withTitle: "Stop and Quit")
        guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
        basket?.cancel()
        system?.archives.cancel()
        Task {
            while basket?.isBusy == true || system?.archives.work != nil {
                try? await Task.sleep(for: .milliseconds(100))
            }
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_: NSApplication) -> Bool {
        true
    }
}

struct AppCommands: Commands {
    let model: AppModel

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button("Helper…") { model.system.helper.isSheetShown = true }
        }
        CommandGroup(replacing: .newItem) {
            Button("Scan a Folder…") { model.chooseFolder() }.keyboardShortcut("o")
        }
        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Add to Basket") {
                if let session = model.currentSession { model.basket.add(Array(session.selection), from: session) }
            }
            .keyboardShortcut(.delete).disabled(model.currentSession?.selection.isEmpty != false || model.basket.isBusy)
        }
        CommandGroup(replacing: .textEditing) {
            Button("Find in This Scan") { model.currentSession?.isSearching = true }
                .keyboardShortcut("f").disabled(model.currentSession?.tree == nil)
        }
        CommandMenu("Go") {
            let session = model.currentSession
            Button("Back") { session?.goBack() }
                .keyboardShortcut("[").disabled(session?.isBrowsing != true || session?.backStack.isEmpty != false)
            Button("Forward") { session?.goForward() }
                .keyboardShortcut("]").disabled(session?.isBrowsing != true || session?.forwardStack.isEmpty != false)
            Button("Enclosing Folder") { session?.goUp() }
                .keyboardShortcut(.upArrow).disabled(session?.isBrowsing != true || session?.canGoUp != true)
        }
        CommandMenu("Tools") {
            ForEach(Array(Tool.allCases.enumerated()), id: \.element) { index, tool in
                Button(tool.title) { model.destination = .tool(tool) }
                    .keyboardShortcut(KeyEquivalent(Character(String((index + 1) % 10))))
            }
        }
        CommandMenu("Scan") {
            let session = model.selection.map { model.session(for: $0) }
            Button(session?.tree == nil ? "Scan" : "Scan Again") { session?.startScan() }
                .keyboardShortcut("r").disabled(session?.isReading != false || model.basket.isBusy)
            Button("Stop Scanning") { session?.cancelScan() }
                .keyboardShortcut(".").disabled(session?.isReading != true)
        }
    }
}
