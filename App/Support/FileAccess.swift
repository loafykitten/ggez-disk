import AppKit
import Foundation

/// Whether macOS lets the app see everything (Full Disk Access).
enum FileAccess {
    case granted, denied, unknown

    static func current() -> FileAccess {
        // Only readable with Full Disk Access. Opened read-only and closed right away.
        let path = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        if descriptor >= 0 {
            close(descriptor)
            return .granted
        }
        return errno == EPERM || errno == EACCES ? .denied : .unknown
    }

    static func openSettings() {
        let link = "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles"
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
    }
}
