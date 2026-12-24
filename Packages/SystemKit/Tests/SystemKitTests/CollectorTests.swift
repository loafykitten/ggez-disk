import Foundation
@testable import ProcessKit
@testable import SystemKit
import Testing

private func plist(_ value: Any) -> Data {
    // Test values are always valid.
    // swiftlint:disable:next force_try
    try! PropertyListSerialization
        .data(fromPropertyList: value, format: .xml, options: 0)
}

/// A folder that is removed again afterwards.
final class TemporaryFolder {
    let path: String

    init() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "ggez-test-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        path = url.resolvingSymlinksInPath().path
    }

    func write(_ name: String, _ data: Data = Data("x".utf8)) throws {
        let url = URL(filePath: path + "/" + name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    deinit { try? FileManager.default.removeItem(atPath: path) }
}

struct SleepBlockerTests {
    @Test func `finds the app behind a system service`() throws {
        let blocker = try #require(SleepBlocker([
            "AssertType": "PreventUserIdleSystemSleep", "AssertName": "Playing audio", "AssertLevel": 255,
            "Process Name": "coreaudiod", "AssertionOnBehalfOfPID": 42, "GlobalUniqueID": 7,
        ], pid: 9))
        #expect(blocker.pid == 42)
        #expect(blocker.through == "coreaudiod")
        #expect(blocker.effect == .system)
    }

    @Test func `leaves out what doesn't keep the Mac awake`() {
        for type in ["UserIsActive", "ExternalMedia", "BackgroundTask", "InternalPreventDisplaySleep"] {
            #expect(SleepBlocker(["AssertType": type], pid: 1) == nil)
        }
        #expect(SleepBlocker(["AssertType": "NoDisplaySleepAssertion", "AssertLevel": 0], pid: 1) == nil)
        #expect(SleepBlocker([
            "AssertType": "PreventUserIdleSystemSleep", "Process Name": "powerd",
            "AssertName": "Powerd - Prevent sleep while display is on",
        ], pid: 1) == nil)
    }

    @Test func `sees a real one`() {
        let result = Process()
        result.executableURL = URL(filePath: "/usr/bin/caffeinate")
        result.arguments = ["-i", "-t", "20"]
        try? result.run()
        defer { result.terminate() }
        let end = Date.now.addingTimeInterval(5)
        while Date.now < end, !SleepBlocker.current().contains(where: { $0.pid == result.processIdentifier }) {
            Thread.sleep(forTimeInterval: 0.05)
        }
        #expect(SleepBlocker.current().contains { $0.pid == result.processIdentifier && $0.effect == .system })
    }
}

struct StartupItemTests {
    @Test func `reads the files`() throws {
        let home = try TemporaryFolder()
        try home.write("Library/LaunchAgents/a.plist", plist([
            "Label": "com.example.a", "ProgramArguments": ["/bin/sh", "-c", "/Users/x/run.sh", "/opt/x.sh"],
            "RunAtLoad": true,
        ]))
        try home.write(
            "Library/LaunchAgents/b.plist",
            plist(["Label": "com.example.b", "Program": "/opt/b", "StartInterval": 60])
        )
        try home.write("Library/LaunchAgents/broken.plist", Data("nope".utf8))
        try home.write("Some.app/Contents/Library/LaunchDaemons/c.plist", plist([
            "Label": "com.example.c", "BundleProgram": "Contents/MacOS/c", "KeepAlive": true,
        ]))
        let items = StartupItems.fromFiles(home: home.path, apps: [home.path + "/Some.app"])
            .filter { $0.label.hasPrefix("com.example.") }
        #expect(items.map(\.label) == ["com.example.a", "com.example.b", "com.example.c"])
        #expect(items.map(\.start) == [.atLogin, .onSchedule, .atLogin])
        #expect(items[0].script == "/Users/x/run.sh")
        #expect(items[0].canSwitch)
        #expect(items[2].program == home.path + "/Some.app/Contents/MacOS/c")
        #expect(items[2].staysRunning)
        #expect(!items[2].canSwitch)
        #expect(items[2].target(user: 501) == "system/com.example.c")
        // A second file with the same label is shown too, as a different item.
        try home.write("Library/LaunchAgents/z.plist", plist(["Label": "com.example.a", "Program": "/opt/other"]))
        let twice = StartupItems.fromFiles(home: home.path, apps: []).filter { $0.label == "com.example.a" }
        #expect(twice.count == 2)
        #expect(Set(twice.map(\.id)).count == 2)
    }

    /// Its startup items are still there, so they mustn't look removed.
    @Test func `an app that can't be read still has startup items`() throws {
        let home = try TemporaryFolder()
        try home.write(
            "Applications/Odd.app/Contents/Library/LaunchAgents/a.plist",
            plist(["Label": "com.example.odd", "Program": "/x"])
        )
        #expect(AppInventory.apps(home: home.path).allSatisfy { $0.name != "Odd" })
        #expect(StartupItems.installed(home: home.path).contains { $0.label == "com.example.odd" })
    }

    @Test func `reads launchctl`() {
        let text = """
        gui/501/com.example = {
        \tactive count = 8
        \tstate = running
        \truns = 14
        \tpid = 1296
        \tlast exit code = 78: EX_CONFIG
        \tspawn = {
        \t\tpid = 5
        \t}
        }
        """
        #expect(StartupItems.details(text) == .init(pid: 1296, runs: 14, lastExit: 78))
        #expect(StartupItems.details("\tlast exit code = (never exited)\n") == .init())
        let states = StartupItems.disabledStates("""
        \tdisabled services = {
        \t\t"a.b" => enabled
        \t\t"c d" => disabled
        \t\t"old" => true
        \t}
        """)
        #expect(states == ["a.b": true, "c d": false, "old": false])
    }

    @Test func `notices one that keeps failing`() {
        var item = StartupItem(label: "a", scope: .user, file: "", program: "/x", start: .atLogin, staysRunning: true)
        item.runs = 500
        item.lastExit = 1
        #expect(item.keepsFailing)
        item.lastExit = 0
        #expect(!item.keepsFailing)
        item.lastExit = 1
        item.runs = 2
        #expect(!item.keepsFailing)
    }

    @Test func `reads names from certificates`() {
        #expect(Signature
            .developerName("Developer ID Application: Some Company (US) (ABCDE12345)") == "Some Company (US)")
        #expect(Signature.developerName("Apple Mac OS Application Signing") == "Apple Mac OS Application Signing")
        #expect(Signature.of("/bin/ls") == .apple)
        #expect(Signature.isApple("/bin/ls"))
        #expect(Signature.of("/etc/hosts") == .none)
        #expect(!Signature.isApple("/etc/hosts"))
    }

    @Test func `parses loaded services from launchctl domain print`() throws {
        let output = """
        gui/501 = {
        \ttype = login
        \tservices = {
        \t\t       0      0 \tio.example.helper
        \t\t    1013      - \tcom.apple.syncdefaultsd
        \t}
        }
        """
        let loaded = try #require(StartupItems.loadedServices(output))
        #expect(loaded == ["io.example.helper", "com.apple.syncdefaultsd"])
        #expect(StartupItems.loadedServices("unexpected format") == nil)
    }
}

struct BackgroundItemTests {
    @Test func `reads Apple's list`() throws {
        let items = try #require(BackgroundItem.parse("""
        ========================
         Records for UID -2 : FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE
        ========================

         ServiceManagement migrated: true

         Items:

         #1:
                         UUID: F454F426-A5CA-408C-9905-A1DA6C6D1F3D
                         Name: Example Helper
               Developer Name: Example Ltd
              Team Identifier: ABCDE12345
                         Type: legacy daemon (0x10010)
                        Flags: [ legacy ] (0x1)
                  Disposition: [enabled, allowed, notified] (0xb)
                   Identifier: 16.com.example.helper
                          URL: file:///Library/LaunchDaemons/com.example%20helper.plist
                     Last Use: 2026-08-05 23:11:15-05:00
          Embedded Item Identifiers:
            #1: 16.com.example.ControlServer

         #2:
                         UUID: 5AFB030F-BD36-4D83-B7D4-F9263DE96ADD
                         Name: (null)
               Developer Name: (null)
                         Type: app (0x2)
                  Disposition: [enabled, disallowed, notified, alerted] (0x29)
                   Identifier: 2.com.example.app
                          URL: (null)
        ========================
         Records for UID 501 : 3B3BD170-1C95-40F2-91C8-B77BB4E3E784
        ========================
         Items:

         #1:
                         UUID: 5AFB030F-BD36-4D83-B7D4-F9263DE96ADD
                         Name: Third
                         Type: login item (0x4)
                  Disposition: [disabled, allowed, notified] (0xa)
                   Identifier: 4.com.example.login
        """))
        #expect(items.count == 3)
        #expect(items.map(\.kind) == [.daemon, .app, .loginItem])
        #expect(items.map(\.user) == [-2, -2, 501])
        #expect(items.map(\.isOn) == [true, true, false])
        #expect(items.map(\.isBlocked) == [false, true, false])
        #expect(items[0].identifier == "com.example.helper")
        #expect(items[0].place == "/Library/LaunchDaemons/com.example helper.plist")
        #expect(items[0].lastUse == Date(timeIntervalSince1970: 1_785_989_475))
        #expect(items[1].name == "2.com.example.app")
        #expect(items[1].developer == nil)
        #expect(BackgroundItem.parse("error: something else") == nil)
    }

    @Test func `date parser matches DateFormatter`() {
        let btmFormatter = DateFormatter()
        btmFormatter.locale = Locale(identifier: "en_US_POSIX")
        btmFormatter.dateFormat = "yyyy-MM-dd HH:mm:ssxxx"
        for text in [
            "2026-08-05 23:11:15-05:00",
            "2024-02-29 00:00:00+00:00",
            "2026-12-31 23:59:59+0530",
            "2000-02-29 12:34:56Z",
            "1970-01-01 00:00:00+0000",
        ] {
            #expect(BackgroundItem.date(text) == btmFormatter.date(from: text), "mismatch for \(text)")
        }
        #expect(BackgroundItem.date("2025-02-29 12:00:00Z") == nil)
        #expect(BackgroundItem.date("not a date") == nil)

        let crashFormatter = DateFormatter()
        crashFormatter.locale = Locale(identifier: "en_US_POSIX")
        crashFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss xx"
        for text in [
            "2026-12-23 18:27:46.00 -0600",
            "2026-12-23 18:29:15.163 -0600",
            "2024-02-29 01:02:03 +0200",
        ] {
            let stripped = text.replacing(/\.[0-9]+/, with: "")
            #expect(CrashReports.date(text) == crashFormatter.date(from: stripped), "mismatch for \(text)")
        }
        #expect(CrashReports.date("2026-12-23 18:27:46. -0600") == nil)
    }
}

struct CrashReportTests {
    private static func ips(_ header: String, _ body: String) -> Data {
        Data((header + "\n" + body).utf8)
    }

    @Test func `reads a crash`() throws {
        let report = try #require(CrashReports.parse(Self.ips(
            // swiftlint:disable:next line_length
            #"{"app_name":"Helper","timestamp":"2026-12-23 18:27:46.00 -0600","app_version":"1.2","bug_type":"309","bundleID":"com.example","is_first_party":0}"#,
            #"""
            {"procPath":"/Applications/Some App.app/Contents/MacOS/Helper",
            "exception":{"type":"EXC_CRASH","signal":"SIGABRT"},"termination":{"namespace":"SIGNAL","indicator":"Abort trap: 6"},
            "faultingThread":0,"threads":[{"frames":[{"imageIndex":0},{"imageIndex":1}]}],
            "usedImages":[{"name":"libsystem_kernel.dylib"},{"name":"Plugin"}]}
            """#
        ), file: "/x"))
        #expect(report.kind == .crash)
        #expect(report.name == "Some App")
        #expect(report.version == "1.2")
        #expect(report.reason == "It gave up after an error")
        #expect(report.detail == "EXC_CRASH · SIGABRT · Abort trap: 6 · in Plugin")
        #expect(report.date == Date(timeIntervalSince1970: 1_798_072_066))
    }

    @Test func `leaves out reports made on purpose, and unknown ones`() {
        let time = #""timestamp":"2026-12-23 18:27:46.00 -0600""#
        #expect(CrashReports
            .parse(Self.ips("{\(time),\"bug_type\":\"309\",\"is_simulated\":1}", "{}"), file: "") == nil)
        #expect(CrashReports.parse(Self.ips("{\(time),\"bug_type\":\"999\"}", "{}"), file: "") == nil)
        #expect(CrashReports.parse(Data("{".utf8), file: "") == nil)
        #expect(CrashReports.parse(Data(), file: "") == nil)
        // The report itself is damaged, but its header still says something.
        #expect(CrashReports.parse(Self.ips("{\(time),\"bug_type\":\"309\",\"app_name\":\"A\"}", "{oops"), file: "")?
            .name == "A")
    }

    @Test func `reads a memory report and an overuse report`() throws {
        let memory = try #require(CrashReports.parse(Self.ips(
            #"{"timestamp":"2026-12-23 18:27:46.00 -0600","bug_type":"298"}"#, #"{"largestProcess":"Big"}"#
        ), file: ""))
        #expect(memory.kind == .memory)
        #expect(memory.name == "Big")
        let writes = try #require(CrashReports.parse(Data("""
        Date/Time:        2026-12-23 18:29:15.163 -0600
        End time:         2026-12-23 18:33:55.807 -0600
        Command:          Tool
        Path:             /Applications/Tool.app/Contents/MacOS/Tool
        Version:          2.0 (31)
        Event:            disk writes
        Writes:           2147.50 MB of file backed memory dirtied over 281 seconds
        """.utf8), file: ""))
        #expect(writes.kind == .overuse)
        #expect(writes.version == "2.0")
        #expect(writes.reason == "Wrote an unusual amount to the drive")
        #expect(!writes.isFromApple)
    }
}

struct DriveHealthTests {
    @Test func `reads wear`() throws {
        let drive = try #require(DriveHealth.drive("disk0", [
            "TotalSize": Int64(500_277_792_768), "MediaName": "SSD ", "Internal": true, "SolidState": true,
            "BusProtocol": "Apple Fabric", "SMARTStatus": "Verified",
            "SMARTDeviceSpecificKeysMayVaryNotGuaranteed": [
                "PERCENTAGE_USED": 2, "AVAILABLE_SPARE": 100, "AVAILABLE_SPARE_THRESHOLD": 99,
                "DATA_UNITS_WRITTEN_0": 206_141_601,
                "TEMPERATURE": 315, "MEDIA_ERRORS_0": 0, "POWER_ON_HOURS_0": 2926,
            ],
        ]))
        #expect(drive.name == "SSD")
        #expect(drive.isFailing == false)
        let wear = try #require(drive.wear)
        #expect(wear.percentUsed == 2)
        #expect(wear.bytesWritten == 105_544_499_712_000)
        #expect(wear.celsius == 42)
        #expect(!wear.needsAttention)
    }

    @Test func `says nothing when the drive says nothing`() throws {
        let drive = try #require(DriveHealth.drive("disk4", ["TotalSize": Int64(1000), "SMARTStatus": "Not Supported"]))
        #expect(drive.wear == nil)
        #expect(drive.isFailing == nil)
        #expect(DriveHealth.drive("disk4", [:]) == nil)
    }

    @Test func `finds the drive a volume is on`() {
        let result = DriveHealth.volumes(in: ["AllDisksAndPartitions": [
            ["DeviceIdentifier": "disk3", "APFSPhysicalStores": [["DeviceIdentifier": "disk0s2"]], "APFSVolumes": [
                ["VolumeName": "Macintosh HD", "MountPoint": "/"], [
                    "VolumeName": "Preboot",
                    "MountPoint": "/System/Volumes/Preboot",
                ],
                ["VolumeName": "Recovery"],
            ]],
            ["DeviceIdentifier": "disk12", "Partitions": [["VolumeName": "Stick", "MountPoint": "/Volumes/Stick"]]],
        ]])
        #expect(result == ["disk0": ["Macintosh HD"], "disk12": ["Stick"]])
    }

    @Test func `points out slow connections`() {
        #expect(PhysicalDrive.USBLink(bitsPerSecond: 480_000_000, version: 2.1).couldBeFaster)
        #expect(!PhysicalDrive.USBLink(bitsPerSecond: 480_000_000, version: 2.0).couldBeFaster)
        #expect(!PhysicalDrive.USBLink(bitsPerSecond: 10_000_000_000, version: 3.2).isSlow)
    }

    @Test func `reads snapshots and backups`() {
        let id = UUID()
        let snapshots = LocalSnapshots.parse(plist(["Snapshots": [
            ["SnapshotName": "com.apple.TimeMachine.2026-12-24-130703.local", "SnapshotUUID": id.uuidString],
            ["SnapshotName": "com.apple.os.update-ABC", "SnapshotUUID": UUID().uuidString],
            ["SnapshotName": "com.apple.TimeMachine.2026-12-24-130703.local"],
        ]]))
        #expect(snapshots?.map(\.id) == [id])
        #expect(LocalSnapshots.parse(Data("no".utf8)) == nil)
        #expect(LocalSnapshots.deleteArguments(id) == [
            "apfs",
            "deleteSnapshot",
            "/System/Volumes/Data",
            "-uuid",
            id.uuidString,
        ])
        let dates = [Date(timeIntervalSince1970: 1), Date(timeIntervalSince1970: 5)]
        func history(_ destinations: Any) -> BackupState.History {
            DriveHealth.history(["Destinations": destinations])
        }
        #expect(history([["SnapshotDates": dates]]) == .last(dates[1], isComplete: true))
        #expect(history([["SnapshotDates": [Date]()]]) == .noneYet)
        #expect(history([["SnapshotDates": dates], ["SnapshotDates": "odd"]]) == .last(dates[1], isComplete: false))
        for odd: Any in [[["SnapshotDates": "odd"]], [[String: Any]()], "odd", [[String: Any]]()] {
            #expect(history(odd) == .unclear)
        }
        #expect(DriveHealth.history([:]) == .unclear)
    }
}

struct PermissionTests {
    private func database(_ folder: TemporaryFolder, _ sql: String) -> String {
        let path = folder.path + "/TCC.db"
        #expect(Command.runBlocking("/usr/bin/sqlite3", [path, sql]).isSuccess)
        return path
    }

    @Test func `reads grants`() throws {
        let folder = try TemporaryFolder()
        let path = database(folder, """
        CREATE TABLE access (service TEXT, client TEXT, client_type INTEGER, auth_value INTEGER,
        last_modified INTEGER, indirect_object_identifier TEXT);
        INSERT INTO access VALUES ('kTCCServiceCamera','com.example',0,2,100,'UNUSED'),('kTCCServiceMicrophone','/bin/x',1,0,0,NULL),
        ('kTCCServicePhotos','com.example',0,3,5,NULL),
        ('kTCCServiceAppleEvents','com.example',0,2,5,'com.a'),('kTCCServiceAppleEvents','com.example',0,2,5,'com.b'),
        ('kTCCServiceCalendar','com.example',0,1,5,NULL);
        """)
        let grants = try Permissions.read(path, isSystemWide: true)
        #expect(grants.map(\.answer) == [.allowed, .denied, .limited, .allowed, .allowed])
        #expect(grants.map(\.target) == [nil, nil, nil, "com.a", "com.b"])
        #expect(Set(grants.map(\.id)).count == 5)
        #expect(grants[1].isPath)
        #expect(grants[1].changed == nil)
        #expect(Permissions.service("kTCCServiceCamera").name == "Camera")
        #expect(Permissions.service("kTCCServiceBrandNewThing").name == "Brand New Thing")
    }

    @Test func `doesn't guess when the format changed`() throws {
        let folder = try TemporaryFolder()
        let path = database(folder, "CREATE TABLE access (service TEXT, app TEXT);")
        #expect(throws: Permissions.Problem.unknownFormat) { try Permissions.read(path, isSystemWide: true) }
        #expect(try Permissions.read(folder.path + "/missing", isSystemWide: true).isEmpty)
    }
}

struct AppInventoryTests {
    @Test func `reads processor types`() {
        #expect(MachO.architectures(in: [0xCF, 0xFA, 0xED, 0xFE, 0x07, 0, 0, 0x01][...])?.isIntelOnly == true)
        #expect(MachO.architectures(in: [0xCF, 0xFA, 0xED, 0xFE, 0x0C, 0, 0, 0x01][...]) == .appleSilicon)
        var both: [UInt8] = [0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 2]
        both += [1, 0, 0, 7] + [UInt8](repeating: 0, count: 16) + [1, 0, 0, 12] + [UInt8](repeating: 0, count: 16)
        #expect(MachO.architectures(in: both[...]) == [.intel, .appleSilicon])
        // A Java class.
        #expect(MachO.architectures(in: [0xCA, 0xFE, 0xBA, 0xBE, 0, 0, 0, 52][...]) == nil)
        #expect(MachO.architectures(in: [0x23, 0x21][...]) == nil)
        #expect(MachO.architectures(of: "/bin/ls")?.contains(.appleSilicon) == true)
        #expect(MachO.architectures(of: "/etc/hosts") == nil)
    }

    @Test func `finds related files, and says how sure it is`() throws {
        let home = try TemporaryFolder()
        for path in [
            "Library/Containers/com.example.app/x", "Library/Preferences/com.example.app.plist",
            "Library/Preferences/com.example.application.plist", "Library/Application Support/My App/x",
            "Library/Caches/com.example.app.helper/x", "Library/Application Support/Other/x",
        ] {
            try home.write(path)
        }
        let app = InstalledApp(path: "/nowhere/My App.app", name: "My App", bundleID: "com.example.App", version: "1")
        let found = AppInventory.related(to: app, home: home.path).filter { $0.path.hasPrefix(home.path) }
        #expect(Set(found.filter { $0.evidence == .certain }.map { ($0.path as NSString).lastPathComponent })
            == ["com.example.app", "com.example.app.plist", "com.example.app.helper"])
        #expect(found.filter { $0.evidence == .likely }.map { ($0.path as NSString).lastPathComponent } == ["My App"])
    }

    @Test func `finds Intel parts`() throws {
        let home = try TemporaryFolder()
        let intel = Data([0xCF, 0xFA, 0xED, 0xFE, 0x07, 0, 0, 0x01]), arm = Data([
            0xCF,
            0xFA,
            0xED,
            0xFE,
            0x0C,
            0,
            0,
            0x01,
        ])
        try home.write(
            "Applications/New.app/Contents/Info.plist",
            plist(["CFBundleExecutable": "New", "CFBundleShortVersionString": "3"])
        )
        try home.write("Applications/New.app/Contents/MacOS/New", arm)
        try home.write("Applications/New.app/Contents/Frameworks/old.dylib", intel)
        for spare in ["Resources/prebuilds/darwin-x64/pty.node", "Frameworks/libswiftAppKit.dylib"] {
            try home.write("Applications/New.app/Contents/" + spare, intel)
        }
        try home.write("Applications/Folder/Old.app/Contents/Info.plist", plist(["CFBundleExecutable": "Old"]))
        try home.write("Applications/Folder/Old.app/Contents/MacOS/Old", intel)
        try home.write("Library/Audio/Plug-Ins/VST3/Synth.vst3/Contents/MacOS/Synth.dylib", intel)
        let apps = AppInventory.apps(home: home.path, roots: [home.path + "/Applications"])
        #expect(apps.map(\.name) == ["New", "Old"])
        #expect(apps[0].version == "3")
        let found = AppInventory.intelItems(apps: apps, home: home.path).filter { $0.path.hasPrefix(home.path) }
        #expect(found.map { String($0.path.dropFirst(home.path.count)) } == [
            "/Applications/New.app/Contents/Frameworks/old.dylib", "/Applications/Folder/Old.app",
            "/Library/Audio/Plug-Ins/VST3/Synth.vst3",
        ])
        #expect(found.map(\.kind) == [.part(of: apps[0].path), .app, .plugin])
    }
}
