import DiskKit
import FileOps
import Foundation
import SystemKit

/// Changes in used space between saved scans of whole drives.
nonisolated enum StorageEvents {
    private static let smallest: Int64 = 1_000_000_000

    static func all(for volumes: [Volume], history: ScanHistory = ScanHistory()) -> [SystemEvent] {
        volumes.flatMap { volume -> [SystemEvent] in
            guard let place = volume.uuid else { return [] }
            let scans = history.records(for: "volume:" + place).compactMap { record in
                history.summary(record)?.used.map { (date: record.date, used: $0) }
            }
            return zip(scans, scans.dropFirst()).compactMap { before, after in
                let change = after.used - before.used
                guard abs(change) >= smallest else { return nil }
                return SystemEvent(
                    date: after.date, noticedAfter: before.date, kind: .storage, change: change > 0 ? .grew : .shrank,
                    title: volume.name, detail: "by \(abs(change).formattedSize)"
                )
            }
        }
    }
}
