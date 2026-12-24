import Darwin
import DiskKit
import Foundation

// Scans a folder or volume and prints totals. Never prints file names unless asked to.
//   ggez-scan <path> [--workers N] [--json] [--names] [--repeat N]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

var path: String?
var workers: Int?
var json = false, names = false, repeats = 1
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--workers": workers = arguments.next().flatMap(Int.init)
    case "--repeat": repeats = arguments.next().flatMap(Int.init) ?? 1
    case "--json": json = true
    case "--names": names = true
    default: path = argument
    }
}

guard let path else { fail("usage: ggez-scan <path> [--workers N] [--json] [--names] [--repeat N]") }

func footprint() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) { pointer in
        pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : 0
}

for _ in 0 ..< repeats {
    do {
        let volume = Volume.mounted().first { $0.mountPath == path }
        let scanner: DiskScanner = if let volume {
            try VolumeScan.scanner(for: volume, workers: workers)
        } else {
            try DiskScanner(path: path, workers: workers ?? 6)
        }
        var result = scanner.runBlocking()
        if let volume { VolumeScan.account(for: volume, in: &result.tree) }
        let tree = result.tree
        let estimate = tree.estimateFreed(removing: tree.children(FileTree.root).filter { tree.kind($0) != .synthetic })
        let seconds = Double(result.duration.components.seconds)
            + Double(result.duration.components.attoseconds) / 1e18
        let report: [String: Any] = [
            "outcome": "\(result.outcome)", "seconds": (seconds * 100).rounded() / 100,
            "files": result.progress.files, "folders": result.progress.folders,
            "unreadable": result.progress.unreadable, "bytes": tree.scannedSize,
            "unaccounted": tree.unaccountedNode.map(tree.size) ?? 0,
            "volumeUsed": volume?.used ?? 0,
            "freesAtLeast": estimate.atLeast, "freesAtMost": estimate.atMost,
            "freesApproximate": estimate.isApproximate,
            "footprintMB": Int(footprint() / 1_000_000),
        ]
        if json {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
            print(String(decoding: data, as: UTF8.self))
        } else {
            for (key, value) in report.sorted(by: { $0.key < $1.key }) {
                print("\(key): \(value)")
            }
        }
        if names {
            for node in tree.childrenBySize(FileTree.root).prefix(20) {
                print(tree.size(node), tree.name(node))
            }
        }
    } catch {
        fail("\(error)")
    }
}
