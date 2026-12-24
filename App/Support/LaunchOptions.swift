import AppKit
import FileOps
import Foundation

/// Launch arguments used by automated tests and demos.
nonisolated struct LaunchOptions {
    /// `--confine-operations-to <path>`, repeatable: file operations are refused anywhere else.
    var confinement: [String]?
    /// `--move-destination <path>`: used instead of the folder picker. Test mode only.
    var moveDestination: String?
    /// `--history <folder>`: keep remembered scans here. Test mode only.
    var historyPath: String?
    /// `--scan <path>`: start scanning right away.
    var scanPath: String?
    /// `--screen <name>`: put the window on the display whose name contains this.
    var screenName: String?
    /// `--window-size 900x600`, together with `--screen`.
    var windowSize: CGSize?
    /// `--hold-folder <name>`: act for a while as if macOS were asking for permission to open this
    /// folder. Development builds only.
    var heldFolder: String?
    /// `--appearance light|dark`
    var appearance: String?
    /// `--demo`: the tools show made-up data, and nothing can be changed.
    var isDemo = false
    /// `--no-helper`, together with `--demo`: as if the helper weren't set up.
    var hidesHelper = false
    /// `--tool <name>`: open one of the tools.
    var tool: Tool?
    /// `--question drive|space|port|sleep`: which part of What's Using It.
    var question: String?
    /// `--record <seconds>`, together with `--tool recorder`: make a recording right away.
    var recordingSeconds: Double?
    /// `--reduce-motion`
    var reduceMotion = false

    static let current = LaunchOptions(arguments: Array(ProcessInfo.processInfo.arguments.dropFirst()))

    init(arguments: [String]) {
        var index = 0
        /// The value after an option. Never swallows the next option, so a missing value can't
        /// hide the test lock.
        func value() -> String? {
            guard index + 1 < arguments.count, !arguments[index + 1].hasPrefix("--") else { return nil }
            index += 1
            return arguments[index]
        }
        while index < arguments.count {
            switch arguments[index] {
            case "--confine-operations-to":
                // A missing path must lock everything down, not unlock it.
                confinement = (confinement ?? []) + [value() ?? ""]
            case "--move-destination": moveDestination = value()
            case "--history": historyPath = value()
            case "--scan": scanPath = value()
            case "--screen": screenName = value()
            case "--window-size": windowSize = value().flatMap(Self.size)
            case "--hold-folder": heldFolder = value()
            case "--appearance": appearance = value()
            case "--reduce-motion": reduceMotion = true
            case "--demo": isDemo = true
            case "--no-helper": hidesHelper = true
            case "--question": question = value()
            case "--record": recordingSeconds = value().flatMap(Double.init)
            case "--tool": tool = value().flatMap(Tool.init(rawValue:))
            default: break
            }
            index += 1
        }
        // Made-up data must never lead to real changes.
        if isDemo { confinement = [""] }
        #if DEBUG
            // A development build opened any other way, such as by double-clicking, can't change files.
            if confinement == nil { confinement = [""] }
        #endif
    }

    private static func size(_ text: String) -> CGSize? {
        let parts = text.split(separator: "x").compactMap { Double($0) }
        return parts.count == 2 ? CGSize(width: parts[0], height: parts[1]) : nil
    }

    /// Tests never read or add to the user's own history.
    var history: ScanHistory {
        guard isTestMode else { return ScanHistory() }
        let standard = FileManager.default.temporaryDirectory.appending(path: "ggez-history-\(getpid())")
        return ScanHistory(folder: historyPath.map { URL(filePath: $0) } ?? standard)
    }

    /// Where the app may remember things about this Mac.
    var storage: URL {
        guard isTestMode else { return URL.applicationSupportDirectory.appending(path: "GGEZ Disk") }
        return FileManager.default.temporaryDirectory.appending(path: "ggez-storage-\(getpid())")
    }

    /// Tests don't mix their unfinished operations with the user's.
    var journal: Journal {
        guard isTestMode else { return Journal() }
        return Journal(folder: historyPath.map { URL(filePath: $0 + "-unfinished") } ?? storage
            .appending(path: "Unfinished"))
    }

    var isTestMode: Bool {
        confinement != nil
    }

    @MainActor var screen: NSScreen? {
        guard let screenName else { return nil }
        return NSScreen.screens.first { $0.localizedName.localizedCaseInsensitiveContains(screenName) }
    }
}
