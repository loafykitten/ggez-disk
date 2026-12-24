import Foundation

/// Translates between where files really live on the startup drive's Data volume and
/// where Finder shows them: `/System/Volumes/Data/Users/x` is `/Users/x`.
public struct PathMapper: Sendable {
    public static let dataVolume = "/System/Volumes/Data"
    public static let system = PathMapper(
        table: (try? String(contentsOfFile: "/usr/share/firmlinks", encoding: .utf8)) ?? "/Users\tUsers"
    )

    private let firmlinks: [(exact: String, prefix: String)]

    init(table: String) {
        firmlinks = table.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t")
            // Every entry in practice maps a path to the same path on the Data volume.
            guard parts.count == 2, parts[0].dropFirst() == parts[1] else { return nil }
            let exact = String(parts[0])
            return (exact, exact + "/")
        }
    }

    /// The one spelling used for display and for comparing against protected paths.
    public func finderPath(_ path: String) -> String {
        guard path.hasPrefix(Self.dataVolume) else { return path }
        let rest = path.dropFirst(Self.dataVolume.count)
        if rest.isEmpty { return "/" }
        guard rest.first == "/" else { return path }
        for entry in firmlinks where rest == entry.exact || rest.hasPrefix(entry.prefix) {
            return String(rest)
        }
        return path
    }
}
