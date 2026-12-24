import Foundation
import SQLite3

/// What one app may do, from macOS's own records.
public struct PermissionGrant: Sendable, Hashable, Identifiable {
    public enum Answer: Sendable {
        case allowed, limited, denied
    }

    public var service: String
    /// A bundle ID, or a path for command-line tools.
    public var client: String
    public var isPath: Bool
    public var answer: Answer
    public var changed: Date?
    /// Recorded for the whole Mac rather than for this user.
    public var isSystemWide: Bool
    /// For controlling other apps: which one.
    public var target: String?

    public var id: String {
        "\(isSystemWide):\(service):\(client):\(target ?? "")"
    }

    public init(
        service: String, client: String, isPath: Bool, answer: Answer, changed: Date?, isSystemWide: Bool,
        target: String? = nil
    ) {
        self.service = service
        self.client = client
        self.isPath = isPath
        self.answer = answer
        self.changed = changed
        self.isSystemWide = isSystemWide
        self.target = target
    }
}

public enum Permissions {
    public enum Problem: Error, Equatable {
        /// Needs Full Disk Access.
        case noAccess
        /// The records don't look like they used to, and guessing would be worse than saying so.
        case unknownFormat
    }

    public static let userDatabase = NSHomeDirectory() + "/Library/Application Support/com.apple.TCC/TCC.db"
    public static let systemDatabase = "/Library/Application Support/com.apple.TCC/TCC.db"

    public static func current() throws(Problem) -> [PermissionGrant] {
        try read(systemDatabase, isSystemWide: true) + read(userDatabase, isSystemWide: false)
    }

    static func read(_ path: String, isSystemWide: Bool) throws(Problem) -> [PermissionGrant] {
        let descriptor = open(path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return [] }
            throw .noAccess
        }
        close(descriptor)
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK
        else { throw .noAccess }
        sqlite3_busy_timeout(database, 2000)

        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        // Fails if any of these columns is gone.
        let query = "SELECT service, client, client_type, auth_value, last_modified, indirect_object_identifier FROM access"
        guard sqlite3_prepare_v2(database, query, -1, &statement, nil) == SQLITE_OK else { throw .unknownFormat }
        var grants: [PermissionGrant] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: break
            case SQLITE_DONE: return grants
            default: throw .unknownFormat
            }
            guard let service = sqlite3_column_text(statement, 0), let client = sqlite3_column_text(statement, 1)
            else { continue }
            let answer: PermissionGrant.Answer
            switch sqlite3_column_int(statement, 3) {
            case 0: answer = .denied
            case 2: answer = .allowed
            case 3, 4: answer = .limited
            // "Not asked yet" and values from the future aren't an answer.
            default: continue
            }
            let changed = sqlite3_column_int64(statement, 4)
            grants.append(PermissionGrant(
                service: String(cString: service), client: String(cString: client),
                isPath: sqlite3_column_int(statement, 2) == 1, answer: answer,
                changed: changed > 0 ? Date(timeIntervalSince1970: TimeInterval(changed)) : nil,
                isSystemWide: isSystemWide,
                // "UNUSED" for everything that isn't about another app.
                target: sqlite3_column_text(statement, 5).map { String(cString: $0) }
                    .flatMap { $0 == "UNUSED" ? nil : $0 }
            ))
        }
    }

    public struct Service: Sendable, Hashable {
        public var name: String
        public var symbol: String
        /// Lets an app see or control a lot.
        public var isPowerful: Bool
        /// The page in System Settings.
        public var page: String?
    }

    public static func service(_ id: String) -> Service {
        let known = known[id.replacing("kTCCService", with: "")]
        return known ?? Service(
            name: id.replacing("kTCCService", with: "").replacing(/([a-z])([A-Z])/) { "\($0.1) \($0.2)" },
            symbol: "questionmark.circle", isPowerful: false, page: nil
        )
    }

    private static let known: [String: Service] = [
        "SystemPolicyAllFiles": Service(
            name: "Full Disk Access",
            symbol: "externaldrive",
            isPowerful: true,
            page: "Privacy_AllFiles"
        ),
        "Accessibility": Service(
            name: "Accessibility",
            symbol: "accessibility",
            isPowerful: true,
            page: "Privacy_Accessibility"
        ),
        "ScreenCapture": Service(
            name: "Screen Recording", symbol: "rectangle.dashed.badge.record", isPowerful: true,
            page: "Privacy_ScreenCapture"
        ),
        "ListenEvent": Service(
            name: "Input Monitoring",
            symbol: "keyboard",
            isPowerful: true,
            page: "Privacy_ListenEvent"
        ),
        "PostEvent": Service(
            name: "Send Keystrokes",
            symbol: "keyboard.badge.ellipsis",
            isPowerful: true,
            page: "Privacy_Accessibility"
        ),
        "AppleEvents": Service(
            name: "Control Other Apps",
            symbol: "gearshape.2",
            isPowerful: true,
            page: "Privacy_Automation"
        ),
        "SystemPolicyAppBundles": Service(
            name: "Change Other Apps",
            symbol: "app.badge",
            isPowerful: true,
            page: "Privacy_AppBundles"
        ),
        "SystemPolicySysAdminFiles": Service(
            name: "Administer This Mac", symbol: "person.badge.key", isPowerful: true,
            page: "Privacy_SystemPolicySysAdminFiles"
        ),
        "DeveloperTool": Service(name: "Developer Tools", symbol: "hammer", isPowerful: true, page: "Privacy_DevTools"),
        "RemoteDesktop": Service(
            name: "Remote Desktop",
            symbol: "display",
            isPowerful: true,
            page: "Privacy_RemoteDesktop"
        ),
        "Microphone": Service(name: "Microphone", symbol: "mic", isPowerful: true, page: "Privacy_Microphone"),
        "Camera": Service(name: "Camera", symbol: "camera", isPowerful: true, page: "Privacy_Camera"),
        "AudioCapture": Service(
            name: "System Audio",
            symbol: "waveform",
            isPowerful: true,
            page: "Privacy_AudioCapture"
        ),
        "SystemPolicyDesktopFolder": Service(
            name: "Desktop",
            symbol: "menubar.dock.rectangle",
            isPowerful: false,
            page: "Privacy_FilesAndFolders"
        ),
        "SystemPolicyDocumentsFolder": Service(
            name: "Documents",
            symbol: "doc",
            isPowerful: false,
            page: "Privacy_FilesAndFolders"
        ),
        "SystemPolicyDownloadsFolder": Service(
            name: "Downloads", symbol: "arrow.down.circle", isPowerful: false, page: "Privacy_FilesAndFolders"
        ),
        "SystemPolicyNetworkVolumes": Service(
            name: "Network Drives",
            symbol: "server.rack",
            isPowerful: false,
            page: "Privacy_FilesAndFolders"
        ),
        "SystemPolicyRemovableVolumes": Service(
            name: "External Drives", symbol: "externaldrive.connected.to.line.below", isPowerful: false,
            page: "Privacy_FilesAndFolders"
        ),
        "SystemPolicyAppData": Service(
            name: "Other Apps' Data",
            symbol: "square.stack",
            isPowerful: true,
            page: "Privacy_AppData"
        ),
        "FileProviderDomain": Service(
            name: "Cloud Files",
            symbol: "icloud",
            isPowerful: false,
            page: "Privacy_FilesAndFolders"
        ),
        "Ubiquity": Service(name: "iCloud", symbol: "icloud", isPowerful: false, page: nil),
        "AddressBook": Service(
            name: "Contacts",
            symbol: "person.crop.circle",
            isPowerful: false,
            page: "Privacy_Contacts"
        ),
        "Calendar": Service(name: "Calendars", symbol: "calendar", isPowerful: false, page: "Privacy_Calendars"),
        "Reminders": Service(name: "Reminders", symbol: "checklist", isPowerful: false, page: "Privacy_Reminders"),
        "Photos": Service(name: "Photos", symbol: "photo", isPowerful: false, page: "Privacy_Photos"),
        "PhotosAdd": Service(name: "Add Photos", symbol: "photo.badge.plus", isPowerful: false, page: "Privacy_Photos"),
        "MediaLibrary": Service(name: "Media Library", symbol: "music.note", isPowerful: false, page: "Privacy_Media"),
        "BluetoothAlways": Service(
            name: "Bluetooth",
            symbol: "dot.radiowaves.right",
            isPowerful: false,
            page: "Privacy_Bluetooth"
        ),
        "SpeechRecognition": Service(
            name: "Speech Recognition",
            symbol: "waveform.badge.mic",
            isPowerful: false,
            page: "Privacy_SpeechRecognition"
        ),
        "Willow": Service(name: "Home", symbol: "homekit", isPowerful: false, page: "Privacy_HomeKit"),
        "FocusStatus": Service(name: "Focus", symbol: "moon", isPowerful: false, page: "Privacy_Focus"),
        "UserTracking": Service(name: "Tracking", symbol: "hand.raised", isPowerful: false, page: "Privacy_Tracking"),
        "Liverpool": Service(name: "iCloud Data", symbol: "icloud", isPowerful: false, page: nil),
    ]
}
