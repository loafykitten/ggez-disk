import Foundation

/// Time Machine's snapshots on the startup drive. The app lists them and the helper deletes one, both
/// with this code, so they can't mean different drives.
public enum LocalSnapshots {
    static let volume = "/System/Volumes/Data"
    public static let listArguments = ["apfs", "listSnapshots", "-plist", volume]

    public static func deleteArguments(_ id: UUID) -> [String] {
        ["apfs", "deleteSnapshot", volume, "-uuid", id.uuidString]
    }

    /// Nil if the text isn't such a list. Only those made by Time Machine. The others belong to macOS and its updates.
    public static func parse(_ data: Data) -> [(id: UUID, date: Date)]? {
        guard let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let snapshots = list["Snapshots"] as? [[String: Any]]
        else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        return snapshots.compactMap { snapshot in
            guard let id = (snapshot["SnapshotUUID"] as? String).flatMap(UUID.init(uuidString:)),
                  let name = snapshot["SnapshotName"] as? String,
                  let match = name
                  .wholeMatch(of: /com\.apple\.TimeMachine\.([0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6})(\.local)?/),
                  let date = formatter.date(from: String(match.1))
            else { return nil }
            return (id, date)
        }
    }
}
