import AppKit
import Foundation

/// Launch arguments used by automated tests and demos.
struct LaunchOptions {
    /// `--confine-operations-to <path>`, repeatable: file operations are refused anywhere else.
    var confinement: [String]?
    /// `--move-destination <path>`: used instead of the folder picker. Test mode only.
    var moveDestination: String?
    /// `--scan <path>`: start scanning right away.
    var scanPath: String?
    /// `--screen <name>`: put the window on the display whose name contains this.
    var screenName: String?
    /// `--appearance light|dark`
    var appearance: String?
    /// `--reduce-motion`
    var reduceMotion = false

    static let current = LaunchOptions(arguments: Array(ProcessInfo.processInfo.arguments.dropFirst()))

    init(arguments: [String]) {
        var iterator = arguments.makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--confine-operations-to":
                // A missing path must lock everything down, not unlock it.
                confinement = (confinement ?? []) + [iterator.next() ?? ""]
            case "--move-destination": moveDestination = iterator.next()
            case "--scan": scanPath = iterator.next()
            case "--screen": screenName = iterator.next()
            case "--appearance": appearance = iterator.next()
            case "--reduce-motion": reduceMotion = true
            default: break
            }
        }
    }

    var isTestMode: Bool {
        confinement != nil
    }

    var screen: NSScreen? {
        guard let screenName else { return nil }
        return NSScreen.screens.first { $0.localizedName.localizedCaseInsensitiveContains(screenName) }
    }
}
