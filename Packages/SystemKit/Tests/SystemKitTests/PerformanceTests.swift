import Foundation
@testable import HelperKit
@testable import HelperServer
@testable import ProcessKit
@testable import SystemKit
import Testing

/// Run with `GGEZ_PERF=1 swift test --package-path Packages/SystemKit -c release --filter SystemPerformanceTests`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["GGEZ_PERF"] != nil), .serialized)
struct SystemPerformanceTests {
    private func measure(_ name: String, warmup: Bool = true, _ body: () throws -> Void) rethrows {
        if warmup { try body() }
        let time = try ContinuousClock().measure(body)
        print("PERF \(name): \(time.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
    }

    private func measureAsync(_ name: String, warmup: Bool = true, _ body: () async throws -> Void) async rethrows {
        if warmup { try await body() }
        let start = ContinuousClock.now
        try await body()
        let time = ContinuousClock.now - start
        print("PERF \(name): \(time.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1))))")
    }

    @Test func usageAndLoadMeter() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var snapshot = Usage.all()
        measure("Usage.all()") {
            snapshot = Usage.all()
        }
        print("PERF Usage.all() items: \(snapshot.items.count), processes: \(snapshot.processes.count)")

        // Simulate ~1000 processes over XPC JSON round-trip.
        var bigItems: [ProcessUsage] = []
        var bigProcs: [RunningProcess] = []
        for i in 0 ..< 1000 {
            let pid = Int32(1000 + i)
            bigItems.append(ProcessUsage(
                pid: pid, cpu: UInt64(i) * 1_000_000_000, memory: UInt64(i) * 1_000_000,
                bytesWritten: UInt64(i) * 4096, energy: UInt64(i) * 100_000
            ))
            bigProcs.append(RunningProcess(
                pid: pid, parent: 1, user: 501, name: "Helper \(i % 80)",
                path: "/Applications/App\(i % 80).app/Contents/MacOS/Helper \(i % 80)", started: 1_700_000_000_000_000
            ))
        }
        let bigInspection = Inspection(items: bigItems, processes: bigProcs, hiddenProcesses: 0)
        var encoded = Data()
        try measure("Usage JSON encode (1000 procs)") {
            encoded = try encoder.encode(bigInspection)
        }
        print("PERF Usage JSON size: \(encoded.count / 1024) KB")
        try measure("Usage JSON decode (1000 procs)") {
            _ = try decoder.decode(Inspection<ProcessUsage>.self, from: encoded)
        }
        var meter = LoadMeter()
        _ = meter.apps(bigInspection, at: .now, clock: 1_700_000_000_000_000)
        measure("LoadMeter.apps (1000 procs)") {
            _ = meter.apps(bigInspection, at: .now + .seconds(2), clock: 1_700_000_002_000_000)
        }
    }

    @Test func writeTallyThroughput() {
        var lines: [String] = []
        lines.reserveCapacity(200_000)
        for i in 0 ..< 200_000 {
            switch i % 4 {
            case 0:
                lines.append(
                    "13:07:51.004638    WrData[A]   D=0x041a1e90  B=0x10000 /dev/disk3s1  "
                        + "build/objects/module\(i % 50)/file\(i % 1000).o   0.000468 W clang.1091300"
                )
            case 1:
                lines.append(
                    "13:07:37.284406  open   F=4  (RWC_T__________)  "
                        + "/Users/dev/project/src/file\(i % 2000).swift   0.000076   swift-frontend.1090880"
                )
            case 2:
                lines.append(
                    "13:07:37.284406  stat64   /Users/dev/project/src/file\(i % 2000).swift   0.000012   swift-frontend.1090880"
                )
            default:
                lines.append(
                    "13:07:37.284406  open   F=4  (R______________)  "
                        + "/usr/lib/libSystem.B.dylib   0.000015   clang.1091300"
                )
            }
        }
        let rawBytes = lines.joined(separator: "\n") + "\n"
        print("PERF fs_usage sample size: \(rawBytes.utf8.count / 1024) KB (\(lines.count) lines)")
        measure("WriteTally 200k lines (String)") {
            var tally = WriteTally()
            for line in lines {
                tally.add(line)
            }
            #expect(!tally.trace.entries.isEmpty)
        }
        let rawBuffer = Array(rawBytes.utf8)
        measure("WriteTally 200k lines (raw bytes)") {
            var tally = WriteTally()
            rawBuffer.withUnsafeBufferPointer { raw in
                var start = 0
                for idx in 0 ..< raw.count where raw[idx] == 10 {
                    if idx > start {
                        tally.add(UnsafeBufferPointer(rebasing: raw[start ..< idx]))
                    }
                    start = idx + 1
                }
            }
            #expect(!tally.trace.entries.isEmpty)
        }
    }

    @Test func recordingAttributionAndPlaces() {
        let now = Date.now
        var newFiles: [RecordingResult.File] = []
        var changedFiles: [RecordingResult.File] = []
        var entries: [WriteTrace.Entry] = []
        newFiles.reserveCapacity(100_000)
        changedFiles.reserveCapacity(50000)
        entries.reserveCapacity(100_000)
        for i in 0 ..< 100_000 {
            let dir = "/Users/dev/Build/DerivedData/Module\(i % 40)/Sub\(i % 20)"
            let path = "\(dir)/Object\(i).o"
            newFiles.append(RecordingResult.File(path: path, size: Int64((i % 500 + 1) * 4096)))
            entries.append(WriteTrace.Entry(
                process: "clang\(i % 4)", name: "Sub\(i % 20)/Object\(i).o", bytes: Int64((i % 500 + 1) * 4096)
            ))
        }
        for i in 0 ..< 50000 {
            let path = "/Users/dev/Build/Cache/Shard\(i % 100)/entry\(i).db"
            changedFiles.append(RecordingResult.File(path: path, size: 8192))
        }
        let raw = RecordingResult(
            started: now.addingTimeInterval(-60), ended: now, newFiles: newFiles, changedFiles: changedFiles,
            goneCount: 500, freeSpace: [100_000_000_000, 99_000_000_000], isIncomplete: false
        )
        let trace = WriteTrace(entries: entries, isTruncated: false)
        var attributed = raw
        measure("RecordingResult.attributed (150k files, 100k trace)") {
            attributed = raw.attributed(with: trace)
        }
        measure("RecordingResult.places (100k new files)") {
            let places = attributed.places()
            #expect(!places.isEmpty)
        }
    }

    @Test func folderSizeMeasure() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "ggez-perf-fsize-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let payload = Data(repeating: 0xAB, count: 4096)
        for d in 0 ..< 200 {
            let dir = base.appending(path: "dir-\(d)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for f in 0 ..< 100 {
                try payload.write(to: dir.appending(path: "f-\(f).dat"))
            }
        }
        measure("FolderSize.measure (20k files, 200 dirs)") {
            let size = FolderSize.measure(base.path)
            #expect(size.items == 20201)
            #expect(size.unreadable == 0)
        }
    }

    @Test func appInventoryRelatedAndIntel() throws {
        let base = FileManager.default.temporaryDirectory.appending(path: "ggez-perf-apps-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        let lib = base.appending(path: "Library")
        for sub in [
            "Application Support", "Caches", "Preferences", "Containers", "Saved Application State",
            "Logs", "HTTPStorages", "WebKit", "LaunchAgents", "Cookies", "Group Containers",
        ] {
            let folder = lib.appending(path: sub)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for i in 0 ..< 200 {
                try Data().write(to: folder.appending(path: "com.example.app\(i).plist"))
            }
        }
        let apps = (0 ..< 50).map { i in
            InstalledApp(
                path: "/Applications/App\(i).app", name: "App\(i)", bundleID: "com.example.app\(i)", version: "1.0"
            )
        }
        measure("AppInventory.related (50 apps × 2200 library entries)") {
            for app in apps {
                _ = AppInventory.related(to: app, home: base.path)
            }
        }
        measure("AppInventory.LibraryIndex.related (50 apps × 2200 library entries)") {
            let index = AppInventory.LibraryIndex(home: base.path)
            for app in apps {
                _ = index.related(to: app)
            }
        }

        // Build 20 fake apps with 500 files each (some executable Mach-O headers) to benchmark intelItems.
        let appsRoot = base.appending(path: "Apps")
        var fakeApps: [InstalledApp] = []
        let armMachO = Data([0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0x00, 0x00, 0x01] + [UInt8](repeating: 0, count: 64))
        let intelMachO = Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0x00, 0x00, 0x01] + [UInt8](repeating: 0, count: 64))
        let plainText = Data("just a resource file".utf8)
        for i in 0 ..< 20 {
            let appDir = appsRoot.appending(path: "Fake\(i).app/Contents")
            let macOSDir = appDir.appending(path: "MacOS")
            let resDir = appDir.appending(path: "Resources")
            let fwDir = appDir.appending(path: "Frameworks")
            for d in [macOSDir, resDir, fwDir] {
                try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
            }
            let exe = macOSDir.appending(path: "Fake\(i)")
            try armMachO.write(to: exe)
            chmod(exe.path, 0o755)
            for j in 0 ..< 20 {
                let dylib = fwDir.appending(path: "lib\(j).dylib")
                try (j == 0 && i % 5 == 0 ? intelMachO : armMachO).write(to: dylib)
            }
            for j in 0 ..< 400 {
                try plainText.write(to: resDir.appending(path: "res\(j).txt"))
            }
            fakeApps.append(InstalledApp(
                path: appsRoot.appending(path: "Fake\(i).app").path, name: "Fake\(i)",
                bundleID: "com.fake.\(i)", version: "1.0", architectures: .appleSilicon
            ))
        }
        measure("AppInventory.intelItems (20 apps, 8400 files)") {
            let found = AppInventory.intelItems(apps: fakeApps, home: base.path)
            #expect(found.count >= 4)
        }
    }

    @Test func timelineCrashesAndBackgroundParsing() {
        // CrashReports.parse on 500 synthetic .ips + 500 .diag
        let ipsText = [
            "{\"app_name\":\"Example\",\"timestamp\":\"2026-12-23 18:27:46.00 -0600\",",
            "\"app_version\":\"2.1\",\"bug_type\":\"309\",\"is_first_party\":0}\n",
            "{\"procName\":\"Example\",\"procPath\":\"/Applications/Example.app/Contents/MacOS/Example\",",
            "\"exception\":{\"type\":\"EXC_BAD_ACCESS\",\"signal\":\"SIGSEGV\"},",
            "\"faultingThread\":0,\"threads\":[{\"frames\":[{\"imageIndex\":0}]}],",
            "\"usedImages\":[{\"name\":\"Example\"}]}",
        ].joined()
        let ipsSample = Data(ipsText.utf8)
        let diagSample = Data("""
        Date/Time:        2026-12-23 18:27:46.123 -0600
        Command:          Example
        Path:             /Applications/Example.app/Contents/MacOS/Example
        Identifier:       com.example.app
        Version:          2.1 (210)
        Event:            disk writes
        Writes:           4.2 GB
        """.utf8)
        measure("CrashReports.parse (1000 reports)") {
            for i in 0 ..< 500 {
                _ = CrashReports.parse(ipsSample, file: "/tmp/a\(i).ips")
                _ = CrashReports.parse(diagSample, file: "/tmp/b\(i).diag")
            }
        }

        // BackgroundItem.parse on 1000 entries
        var btmLines = ["Records for UID 501 : 1000 items"]
        for i in 0 ..< 1000 {
            btmLines.append("""
            #\(i + 1):
            UUID: 00000000-0000-0000-0000-\(String(format: "%012d", i))
            Name: Background Tool \(i)
            Developer Name: Example Inc
            Team Identifier: ABCDE12345
            Type: agent
            Disposition: [enabled, allowed, visible, notified]
            Identifier: 16.com.example.tool\(i)
            URL: file:///Applications/Tool\(i).app/Contents/MacOS/Tool\(i)
            Last Use: 2026-12-20 14:30:00+0000
            """)
        }
        let btmText = btmLines.joined(separator: "\n")
        measure("BackgroundItem.parse (1000 items)") {
            let parsed = BackgroundItem.parse(btmText)
            #expect(parsed?.count == 1000)
        }

        // Timeline.events with 120 inventories × 150 apps + 50 startup items
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var inventories: [Inventory] = []
        for idx in 0 ..< 120 {
            let apps = (0 ..< 150).map { a in
                Inventory.Item(
                    id: "/Applications/App\(a).app", name: "App\(a)",
                    version: a == idx % 150 ? "\(idx).0" : "1.0", path: "/Applications/App\(a).app"
                )
            }
            let startup = (0 ..< 50).map { s in
                Inventory.Item(
                    id: "user:com.ex.s\(s):/Library/LaunchAgents/com.ex.s\(s).plist",
                    name: "com.ex.s\(s)", version: "", path: "/Library/LaunchAgents/com.ex.s\(s).plist"
                )
            }
            inventories.append(Inventory(
                date: start.addingTimeInterval(Double(idx) * 86400), apps: apps, startupItems: startup
            ))
        }
        let startupItems = (0 ..< 50).map { s in
            StartupItem(
                label: "com.ex.s\(s)", scope: .user, file: "/Library/LaunchAgents/com.ex.s\(s).plist",
                program: "/usr/bin/true", start: .atLogin, added: start.addingTimeInterval(Double(s) * 3600)
            )
        }
        let installsList: [[String: Any]] = (0 ..< 500).map { i in
            [
                "date": start.addingTimeInterval(Double(i) * 10000),
                "displayName": "App\(i % 150)",
                "displayVersion": "\(i).0",
                "processName": "appstoreagent",
            ]
        }
        let installData = try? PropertyListSerialization.data(
            fromPropertyList: installsList, format: .binary, options: 0
        )
        measure("Timeline.events (120 inventories, 500 installs)") {
            let events = Timeline.events(
                inventories: inventories, startupItems: startupItems, installHistory: installData, homebrew: []
            )
            #expect(!events.isEmpty)
        }
    }

    @Test func startupItemsTiming() async throws {
        // Measure StartupItems.current using a temp home with 40 synthetic plists pointing to /usr/bin/true.
        let base = FileManager.default.temporaryDirectory.appending(path: "ggez-perf-startup-\(UUID())")
        defer { try? FileManager.default.removeItem(at: base) }
        let agents = base.appending(path: "Library/LaunchAgents")
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        for i in 0 ..< 40 {
            let plist: [String: Any] = [
                "Label": "com.example.perf.agent\(i)",
                "Program": "/usr/bin/true",
                "RunAtLoad": true,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try data.write(to: agents.appending(path: "com.example.perf.agent\(i).plist"))
        }
        await measureAsync("StartupItems.current (40 synthetic + system plists)", warmup: false) {
            let items = await StartupItems.current(home: base.path, apps: [])
            #expect(items.count >= 40)
        }
    }
}
