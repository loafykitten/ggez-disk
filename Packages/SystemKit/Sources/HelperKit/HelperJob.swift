import Foundation
import ProcessKit

/// Everything the helper can be asked to do. There is deliberately no "run this command".
public enum HelperJob: Codable, Sendable, Equatable {
    case version
    case usage
    case openFiles(mount: String)
    case deletedFiles
    case listeners
    /// Apple's list of background items, as text. It's taken apart in the app, not as root.
    case backgroundItems
    case setDaemon(label: String, isOn: Bool)
    /// One measurement of the processor's power use, as a property list.
    case power
    case startRecording
    case stopRecording
    case measure(paths: [String])
    /// One of Time Machine's on the startup drive.
    case deleteSnapshot(id: UUID)
}

public struct HelperError: Error, Codable, Sendable, Equatable, LocalizedError {
    public var message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

public enum Helper {
    public static let label = "com.artoriastech.ggez-system.helper"
    public static let appIdentifier = "com.artoriastech.ggez-system"
    /// Goes up whenever the jobs or their answers change, so the app knows to offer an update.
    public static let version = 3
}

/// One message in, one answer out. The kinds of messages are in `HelperJob`.
@objc public protocol HelperService {
    func perform(_ job: Data, reply: @escaping @Sendable (Data?, Data?) -> Void)
}
