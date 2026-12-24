import AppKit
import Foundation

/// Whether macOS lets the app see everything (Full Disk Access).
enum FileAccess {
    case granted, denied, unknown

    static func current() -> FileAccess {
        // Places that only open with Full Disk Access, and are refused without asking the user.
        // Nothing is read from them. Which ones exist depends on the macOS version.
        let home = NSHomeDirectory()
        for path in [
            "/Library/Application Support/com.apple.TCC/TCC.db",
            home + "/Library/Application Support/com.apple.TCC/TCC.db",
            home + "/Library/Safari", home + "/Library/Messages",
        ] {
            let descriptor = open(path, O_RDONLY | O_CLOEXEC)
            if descriptor >= 0 {
                close(descriptor)
                return .granted
            }
            if errno == EPERM { return .denied }
        }
        return .unknown
    }

    static func openSettings() {
        let link = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }
}
