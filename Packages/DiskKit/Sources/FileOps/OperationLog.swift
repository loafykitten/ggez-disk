import Foundation

/// A plain-text record of everything the app changed, in case the user wonders later.
public struct OperationLog: Sendable {
    public static let standardFile = URL.libraryDirectory.appending(path: "Logs/GGEZ Disk/Operations.log")

    private let file: URL

    public init(file: URL = OperationLog.standardFile) {
        self.file = file
    }

    public func append(_ results: [OperationResult], at date: Date = .now) {
        guard !results.isEmpty else { return }
        let time = date.formatted(.iso8601)
        let lines = results.map { "\(time)  \(Self.describe($0))\n" }.joined()
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        guard let handle = try? FileHandle(forWritingTo: file) else {
            try? Data(lines.utf8).write(to: file)
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(lines.utf8))
    }

    static func describe(_ result: OperationResult) -> String {
        /// Names can contain line breaks, which would make the log misleading.
        func line(_ text: String) -> String {
            text.replacing("\n", with: "\\n")
        }
        let path = line(result.item.path)
        return switch result.outcome {
        case let .trashed(place): "TRASHED  \(path)  ->  \(line(place))"
        case .deleted: "DELETED  \(path)"
        case let .movedOnSameDrive(place): "MOVED    \(path)  ->  \(line(place))"
        case let .moved(place, trash): "MOVED    \(path)  ->  \(line(place))  (original: \(line(trash)))"
        case let .copied(place, reason): "COPIED   \(path)  ->  \(line(place))  (original kept: \(line(reason)))"
        case let .failed(error): "SKIPPED  \(path)  (\(line(error.message)))"
        }
    }
}
