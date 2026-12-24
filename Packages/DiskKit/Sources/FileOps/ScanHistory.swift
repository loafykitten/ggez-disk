import CryptoKit
import DiskKit
import Foundation

/// Summaries of earlier scans, kept on this Mac so later ones can be compared with them.
public struct ScanHistory: Sendable {
    public struct Record: Sendable, Identifiable, Hashable {
        public var id: UUID
        public var date: Date
        var file: URL
    }

    private struct Stored: Codable {
        var version = 1
        var id: UUID
        var date: Date
        var summary: ScanSummary
    }

    /// Cached `used` total per scan file, checked against file size and modification time so
    /// timelines don't have to decompress and decode every saved scan just for one number.
    private struct UsedCacheEntry: Codable {
        var size: Int
        var modified: TimeInterval
        var used: Int64?
        /// Over everything above and the scan's name. A wrong number here would look like real growth.
        var check: String

        init(name: String, size: Int, modified: TimeInterval, used: Int64?) {
            (self.size, self.modified, self.used) = (size, modified, used)
            check = Self.check(name, size, modified, used)
        }

        func isIntact(name: String) -> Bool {
            check == Self.check(name, size, modified, used)
        }

        private static func check(_ name: String, _ size: Int, _ modified: TimeInterval, _ used: Int64?) -> String {
            let text = "\(name)|\(size)|\(modified.bitPattern)|\(used.map(String.init) ?? "none")"
            return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        }
    }

    private static let usedCacheName = "used.json"

    public static let standardFolder = URL.applicationSupportDirectory.appending(path: "GGEZ Disk/History")
    static let maximumRecords = 30
    /// Scans closer together than this say little about growth, so only the latest is kept.
    static let shortInterval: TimeInterval = 3600

    private let folder: URL

    public init(folder: URL = ScanHistory.standardFolder) {
        self.folder = folder
    }

    /// `place` identifies what was scanned: a drive's permanent ID, or a folder's location.
    private func folder(for place: String) -> URL {
        let hash = SHA256.hash(data: Data(place.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return folder.appending(path: hash)
    }

    /// Oldest first.
    public func records(for place: String) -> [Record] {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder(for: place), includingPropertiesForKeys: nil
        )) ?? []
        return files.compactMap { file -> Record? in
            // "<seconds since 1970>_<id>.scan", so listing doesn't have to read every file.
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "_")
            guard file.pathExtension == "scan", parts.count == 2, let seconds = TimeInterval(parts[0]),
                  let id = UUID(uuidString: String(parts[1]))
            else { return nil }
            return Record(id: id, date: Date(timeIntervalSince1970: seconds), file: file)
        }.sorted { $0.date < $1.date }
    }

    public func summary(_ record: Record) -> ScanSummary? {
        guard let packed = try? Data(contentsOf: record.file) as NSData,
              let data = try? packed.decompressed(using: .lzfse) as Data,
              let stored = try? PropertyListDecoder().decode(Stored.self, from: data),
              stored.version == 1, stored.summary.isValid
        else { return nil }
        return stored.summary
    }

    /// Saves a scan. Saving again with the same `id` and `date` updates it.
    @discardableResult
    public func save(_ summary: ScanSummary, id: UUID, date: Date, for place: String) -> Bool {
        let folder = folder(for: place)
        let name = "\(Int(date.timeIntervalSince1970))_\(id.uuidString).scan"
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        do {
            // Names of files are private, so other accounts on this Mac can't read them.
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
            )
            let data = try encoder.encode(Stored(id: id, date: date, summary: summary))
            let packed = try (data as NSData).compressed(using: .lzfse) as Data
            let file = folder.appending(path: name)
            try packed.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {
            return false
        }
        tidy(place, keeping: id)
        return true
    }

    /// Used space for each saved scan of `place`, oldest first, reading from the tiny index when
    /// possible instead of decompressing every scan.
    public func usedSpaces(for place: String) -> [(date: Date, used: Int64)] {
        let dir = folder(for: place)
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: keys
        )) ?? []
        let records: [(record: Record, size: Int?, modified: TimeInterval?)] = files.compactMap { file in
            let parts = file.deletingPathExtension().lastPathComponent.split(separator: "_")
            guard file.pathExtension == "scan", parts.count == 2, let seconds = TimeInterval(parts[0]),
                  let id = UUID(uuidString: String(parts[1]))
            else { return nil }
            let values = try? file.resourceValues(forKeys: Set(keys))
            let record = Record(id: id, date: Date(timeIntervalSince1970: seconds), file: file)
            return (record, values?.fileSize, values?.contentModificationDate?.timeIntervalSince1970)
        }.sorted { $0.record.date < $1.record.date }

        var cache = loadUsedCache(in: dir)
        var dirty = false
        var result: [(date: Date, used: Int64)] = []
        result.reserveCapacity(records.count)
        for entry in records {
            let name = entry.record.file.lastPathComponent
            if let size = entry.size, let modified = entry.modified,
               let cached = cache[name], cached.size == size, cached.modified == modified, cached.isIntact(name: name)
            {
                if let used = cached.used { result.append((entry.record.date, used)) }
                continue
            }
            if let decoded = summary(entry.record) {
                if let used = decoded.used { result.append((entry.record.date, used)) }
                // Only if it's still the file that was looked at before reading it.
                let now = try? URL(filePath: entry.record.file.path).resourceValues(forKeys: Set(keys))
                if let size = entry.size, let modified = entry.modified, now?.fileSize == size,
                   now?.contentModificationDate?.timeIntervalSince1970 == modified
                {
                    cache[name] = UsedCacheEntry(name: name, size: size, modified: modified, used: decoded.used)
                    dirty = true
                }
            } else if cache.removeValue(forKey: name) != nil {
                dirty = true
            }
        }
        let validNames = Set(records.map(\.record.file.lastPathComponent))
        if cache.keys.contains(where: { !validNames.contains($0) }) {
            cache = cache.filter { validNames.contains($0.key) }
            dirty = true
        }
        if dirty { saveUsedCache(cache, in: dir) }
        return result
    }

    private func loadUsedCache(in dir: URL) -> [String: UsedCacheEntry] {
        guard let data = try? Data(contentsOf: dir.appending(path: Self.usedCacheName)) else { return [:] }
        return (try? JSONDecoder().decode([String: UsedCacheEntry].self, from: data)) ?? [:]
    }

    private func saveUsedCache(_ cache: [String: UsedCacheEntry], in dir: URL) {
        guard let data = try? JSONEncoder().encode(cache) else { return }
        let file = dir.appending(path: Self.usedCacheName)
        do {
            try data.write(to: file, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        } catch {}
    }

    private func tidy(_ place: String, keeping id: UUID) {
        var records = records(for: place)
        // Keep the first of a quick series and the latest, and drop the ones in between.
        if records.count >= 3, records.last?.id == id {
            let latest = records[records.count - 1], previous = records[records.count - 2]
            if latest.date.timeIntervalSince(previous.date) < Self.shortInterval {
                try? FileManager.default.removeItem(at: previous.file)
                records.remove(at: records.count - 2)
            }
        }
        for record in records.dropLast(Self.maximumRecords) {
            try? FileManager.default.removeItem(at: record.file)
        }
    }

    /// The scan to compare with: the latest that's at least an hour older, or else the one before.
    public func baseline(for current: UUID, at date: Date, in records: [Record]) -> Record? {
        let earlier = records.filter { $0.id != current && $0.date <= date }
        return earlier.last { date.timeIntervalSince($0.date) >= Self.shortInterval } ?? earlier.last
    }

    public func forget(_ place: String) {
        for record in records(for: place) {
            try? FileManager.default.removeItem(at: record.file)
        }
        try? FileManager.default.removeItem(at: folder(for: place).appending(path: Self.usedCacheName))
    }
}
