import AppKit
import Foundation
@testable import ProcessKit
@testable import SystemActions
@testable import SystemKit
import Testing

struct TimelineTests {
    private func item(_ name: String, _ version: String) -> Inventory.Item {
        .init(id: "/Applications/\(name).app", name: name, version: version, path: "/Applications/\(name).app")
    }

    private func day(_ number: Double) -> Date {
        Date(timeIntervalSince1970: number * 86400)
    }

    @Test func `compares inventories`() {
        let old = Inventory(date: day(1), apps: [item("A", "1"), item("B", "1")], startupItems: [])
        let new = Inventory(date: day(3), apps: [item("A", "2"), item("C", "1")], startupItems: [])
        let events = new.events(since: old)
        #expect(events.map(\.title) == ["A", "C", "B"])
        #expect(events.map(\.change) == [.updated, .appeared, .removed])
        #expect(events[0].detail == "1 → 2")
        #expect(events.allSatisfy { $0.noticedAfter == day(1) && $0.date == day(3) })
    }

    @Test func `the same change isn't told twice`() throws {
        let history = try PropertyListSerialization.data(fromPropertyList: [
            ["date": day(2), "displayName": "A", "displayVersion": "2", "processName": "appstoreagent"],
            [
                "date": day(2),
                "displayName": "XProtectPlistConfigData",
                "contentType": "config-data",
                "processName": "softwareupdated",
            ],
            [
                "date": day(1),
                "displayName": "macOS 27.3.1",
                "displayVersion": "27.3.1",
                "processName": "softwareupdated",
            ],
        ], format: .xml, options: 0)
        let events = Timeline.events(inventories: [
            Inventory(date: day(1), apps: [item("A", "1")], startupItems: []),
            Inventory(date: day(3), apps: [item("A", "2")], startupItems: []),
        ], startupItems: [], installHistory: history, homebrew: [])
        #expect(events.map(\.title) == ["XProtectPlistConfigData", "A", "macOS 27.3.1"].sorted {
            ($0 == "macOS 27.3.1" ? 1 : 0, $0) < ($1 == "macOS 27.3.1" ? 1 : 0, $1)
        })
        #expect(events.first { $0.title == "A" }?.detail == "2 · App Store")
        #expect(events.filter(\.isRoutine).map(\.title) == ["XProtectPlistConfigData"])
        #expect(events.last?.detail == "Software Update")
    }

    @Test func `remembers only changes`() throws {
        let folder = try TemporaryFolder()
        let store = InventoryStore(file: URL(filePath: folder.path + "/deep/list.json"))
        store.add(Inventory(date: day(1), apps: [item("A", "1")], startupItems: []))
        store.add(Inventory(date: day(2), apps: [item("A", "1")], startupItems: []))
        let all = store.add(Inventory(date: day(3), apps: [item("A", "2")], startupItems: []))
        #expect(all.count == 2)
        #expect(all[0].confirmed == day(2))
        #expect(store.load() == all)
        let mode = try FileManager.default
            .attributesOfItem(atPath: folder.path + "/deep/list.json")[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func `older inventories don't make up changes`() throws {
        let folder = try TemporaryFolder(), file = URL(filePath: folder.path + "/list.json")
        let item = StartupItem(
            label: "com.example",
            scope: .user,
            file: "/x/a.plist",
            program: "/x",
            start: .atLogin,
            added: day(0)
        )
        var old = Inventory(date: day(1), apps: [], startupItems: [item])
        old.startupItems[0].id = "user:com.example"
        try JSONEncoder().encode([old]).write(to: file)
        let all = InventoryStore(file: file).add(Inventory(date: day(2), apps: [], startupItems: [item]))
        #expect(all.count == 1)
        let events = Timeline.events(inventories: all, startupItems: [item], installHistory: nil, homebrew: [])
        #expect(events.map(\.change) == [.installed])
    }

    @Test func `reads Homebrew receipts`() throws {
        let folder = try TemporaryFolder()
        try folder.write(
            "Cellar/tool/1.2/INSTALL_RECEIPT.json",
            Data(#"{"time":100,"installed_on_request":false}"#.utf8)
        )
        try folder.write("Cellar/bad/1/INSTALL_RECEIPT.json", Data("{".utf8))
        let events = Timeline.homebrew(prefixes: [folder.path])
        #expect(events.map(\.title) == ["tool"])
        #expect(events[0].isRoutine)
    }
}

struct LoadMeterTests {
    @Test func `works out rates, and adds helpers to their app`() throws {
        func inspection(_ cpu: [UInt64]) -> Inspection<ProcessUsage> {
            let app = "/Applications/A.app/Contents/"
            return Inspection(
                items: cpu.enumerated().map {
                    ProcessUsage(
                        pid: Int32($0.offset + 1),
                        cpu: $0.element,
                        memory: 100,
                        bytesWritten: $0.element,
                        energy: $0.element
                    )
                },
                processes: cpu.indices.map {
                    RunningProcess(
                        pid: Int32($0 + 1), parent: 1, user: 501, name: "p\($0)",
                        path: $0 < 2 ? app + "p\($0)" : "/bin/p\($0)",
                        started: 1
                    )
                }, hiddenProcesses: 0
            )
        }
        var meter = LoadMeter()
        let start = ContinuousClock.now
        let first = meter.apps(inspection([0, 1_000_000_000, 0]), at: start)
        #expect(first == nil)
        let second = meter.apps(inspection([1_000_000_000, 2_000_000_000, 500_000_000, 0]), at: start + .seconds(2))
        let apps = try #require(second)
        let app = try #require(apps.first { $0.name == "A" })
        #expect(abs(app.cpu - 1) < 0.001)
        #expect(app.memory == 200)
        #expect(app.pids.sorted() == [1, 2])
        #expect(abs(app.watts - 1) < 0.001)
        #expect(apps.count == 3)
    }

    @Test func `out of sight for a moment isn't a burst of work`() throws {
        func inspection(_ pids: [Int32], cpu: UInt64) -> Inspection<ProcessUsage> {
            Inspection(
                items: pids.map { ProcessUsage(pid: $0, cpu: cpu, memory: 1, bytesWritten: 0, energy: 0) },
                processes: pids.map {
                    RunningProcess(
                        pid: $0,
                        parent: 1,
                        user: 501,
                        name: "p\($0)",
                        path: "/bin/p\($0)",
                        started: $0 == 9 ? 5_500_000 : 1
                    )
                }, hiddenProcesses: 0
            )
        }
        var meter = LoadMeter()
        let start = ContinuousClock.now
        _ = meter.apps(inspection([1, 2], cpu: 3_600_000_000_000), at: start, clock: 1_000_000)
        _ = meter.apps(inspection([1], cpu: 3_600_000_000_000), at: start + .seconds(2), clock: 5_000_000)
        let result = meter.apps(
            inspection([1, 2, 9], cpu: 3_600_000_000_000),
            at: start + .seconds(4),
            clock: 7_000_000
        )
        let apps = try #require(result)
        #expect(apps.first { $0.name == "p2" }?.cpu == 0)
        // This one really is new.
        #expect(apps.first { $0.name == "p9" }?.cpu == 1800)
    }

    @Test func `measures this Mac`() async throws {
        var meter = LoadMeter()
        _ = meter.system()
        try await Task.sleep(for: .milliseconds(300))
        let load = meter.system()
        #expect((0 ... 1).contains(load.cpu))
        #expect(load.memoryUsed > 1 << 30 && load.memoryUsed <= load.memoryTotal)
    }

    @Test func `reads a power sample`() throws {
        let data = try PropertyListSerialization.data(fromPropertyList: [
            "processor": ["cpu_power": 6190.9, "gpu_power": 1230.46, "ane_power": 0, "combined_power": 7421.35],
            "thermal_pressure": "Nominal",
        ], format: .xml, options: 0)
        let sample = try #require(PowerSample(data + Data([0])))
        #expect(abs(sample.total - 7.42135) < 0.0001)
        #expect(sample.heat == "Nominal")
        #expect(PowerSample(Data("nope".utf8)) == nil)
    }
}

struct RecorderTests {
    private func result(_ files: [(String, Int64)]) -> RecordingResult {
        RecordingResult(
            started: .now, ended: .now, newFiles: files.map { .init(path: $0.0, size: $0.1) }, changedFiles: [],
            goneCount: 0,
            freeSpace: [100, 40, 70], isIncomplete: false
        )
    }

    @Test func `knows the peak and the end`() {
        #expect(result([]).peakUse == 60)
        #expect(result([]).finalUse == 30)
    }

    @Test func `finds out who wrote what`() {
        let result = result([("/Users/a/one/out.bin", 10), ("/Users/a/two/out.bin", 20), ("/Users/a/none", 5)])
        let named = result.attributed(with: WriteTrace(entries: [
            .init(process: "cc", name: "one/out.bin", bytes: 10), .init(
                process: "ld",
                name: "/Users/a/two/out.bin",
                bytes: 1
            ),
            .init(process: "other", name: "out.bin", bytes: 999), .init(process: "x", name: "wo/out.bin", bytes: 999),
        ]))
        #expect(named.newFiles.map(\.writer) == ["cc", "ld", nil])
        #expect(named.writers?.first { $0.name == "ld" }?.newSize == 20)
    }

    @Test func `only whole parts match, unless the name was cut`() {
        func matches(_ name: String, _ path: String) -> Bool {
            RecordingResult.matches(Array(name.utf8), end: Array(path.utf8))
        }
        #expect(matches("b/c", "/a/b/c"))
        #expect(!matches("b/c", "/a/xb/c"))
        #expect(matches("/a/b/c", "/a/b/c"))
        #expect(!matches("/b/c", "/a/b/c"))
        #expect(matches(
            String(repeating: "d", count: 100) + "/" + String(repeating: "e", count: 30),
            "/x/" + String(repeating: "d", count: 200) + "/" + String(repeating: "e", count: 30)
        ))
    }

    @Test func `sums up places`() {
        var files: [(String, Int64)] = (0 ..< 50).map { ("/Users/a/project/build/deep/f\($0)", 100) }
        files += (0 ..< 40).map { ("/Users/a/Library/Caches/c\($0)/x", 1) }
        files.append(("/Applications/New.app/Contents/MacOS/New", 3000))
        let places = result(files).places(limit: 6)
        #expect(places.count <= 6)
        #expect(places[0].path == "/Users/a/project/build/deep")
        #expect(places[1].path.hasPrefix("/Applications/New.app"))
        #expect(places.reduce(0) { $0 + $1.size } == 8040)
        #expect(places.reduce(0) { $0 + $1.files } == 91)
        #expect(result([]).places().isEmpty)
    }

    @Test func `renaming isn't new, unpacking is`() async throws {
        let folder = try TemporaryFolder()
        try folder.write("before", Data(repeating: 1, count: 1 << 20))
        try folder.write("pack/old.bin", Data(repeating: 2, count: 200_000))
        #expect(Command.runBlocking("/usr/bin/touch", ["-t", "202001010000", folder.path + "/pack/old.bin"]).isSuccess)
        #expect(Command.runBlocking("/usr/bin/tar", ["-cf", folder.path + "/a.tar", "-C", folder.path, "pack"])
            .isSuccess)
        try await Task.sleep(for: .milliseconds(1800))
        // Only just there when the recording starts, but there.
        try folder.write("recent", Data(repeating: 3, count: 300_000))
        try await Task.sleep(for: .milliseconds(500))
        let recorder = try #require(FileRecorder(root: folder.path))
        try await Task.sleep(for: .milliseconds(300))
        try FileManager.default.moveItem(atPath: folder.path + "/recent", toPath: folder.path + "/recent2")
        try FileManager.default.moveItem(atPath: folder.path + "/before", toPath: folder.path + "/after")
        try FileManager.default.createDirectory(atPath: folder.path + "/out", withIntermediateDirectories: false)
        #expect(Command.runBlocking("/usr/bin/tar", ["-xf", folder.path + "/a.tar", "-C", folder.path + "/out"])
            .isSuccess)
        try FileManager.default.moveItem(
            atPath: folder.path + "/out/pack/old.bin",
            toPath: folder.path + "/out/final.bin"
        )
        try await Task.sleep(for: .milliseconds(1200))
        let result = await Task.detached { recorder.finish(freeSpace: []) }.value
        #expect(result.newFiles.map { ($0.path as NSString).lastPathComponent } == ["final.bin"])
        #expect(result.changedFiles.map { ($0.path as NSString).lastPathComponent }.sorted() == ["after", "recent2"])
    }

    @Test func `notices new, changed and removed files`() async throws {
        let folder = try TemporaryFolder()
        try folder.write("old")
        try await Task.sleep(for: .milliseconds(1500))
        let recorder = try #require(FileRecorder(root: folder.path))
        try await Task.sleep(for: .milliseconds(300))
        try folder.write("new", Data(repeating: 1, count: 100_000))
        try folder.write("gone")
        let handle = try FileHandle(forWritingTo: URL(filePath: folder.path + "/old"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("more".utf8))
        try handle.close()
        try await Task.sleep(for: .milliseconds(900))
        try FileManager.default.removeItem(atPath: folder.path + "/gone")
        try await Task.sleep(for: .milliseconds(900))
        let result = await Task.detached { recorder.finish(freeSpace: []) }.value
        #expect(result.newFiles.map { ($0.path as NSString).lastPathComponent } == ["new"])
        #expect(result.newFiles.first.map { $0.size >= 100_000 } == true)
        #expect(result.changedFiles.map { ($0.path as NSString).lastPathComponent } == ["old"])
        #expect(result.goneCount == 1)
    }
}

struct ActionTests {
    private func process(
        _ path: String,
        user: UInt32 = getuid(),
        pid: Int32 = 99999,
        started: UInt64? = 1
    ) -> RunningProcess {
        RunningProcess(pid: pid, parent: 1, user: user, name: "x", path: path, started: started)
    }

    @Test func `won't end what macOS needs, or what isn't ours`() {
        #expect(SystemActions.canQuit(process("/Applications/A.app/Contents/MacOS/A")))
        #expect(!SystemActions.canQuit(process("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")))
        #expect(!SystemActions.canQuit(process("/usr/libexec/secd")))
        #expect(SystemActions.canQuit(process("/System/Applications/Preview.app/Contents/MacOS/Preview")))
        #expect(SystemActions.signal(for: process("/bin/zsh")) == SIGHUP)
        #expect(SystemActions.signal(for: process("/opt/homebrew/bin/node")) == SIGTERM)
        #expect(!SystemActions.canQuit(process("/opt/x", user: 0)))
        #expect(!SystemActions.canQuit(process("/opt/x", started: nil)))
        #expect(!SystemActions.canQuit(process("/opt/x", pid: getpid())))
        #expect(!SystemActions.canQuit(process("/opt/x", pid: 1)))
    }

    @MainActor @Test func `says what quitting would really end`() throws {
        // Two real programs, one started by the other, that aren't part of an app.
        let outer = Process()
        outer.executableURL = URL(filePath: "/bin/sh")
        outer.arguments = ["-c", "/bin/sleep 60 & wait"]
        try outer.run()
        defer { outer.terminate() }
        var inner: RunningProcess?
        for _ in 0 ..< 100 where inner == nil {
            inner = ProcessList.current().first { $0.parent == outer.processIdentifier }
            Thread.sleep(forTimeInterval: 0.02)
        }
        let shell = try #require(ProcessList.process(outer.processIdentifier)), child = try #require(inner)
        defer { kill(child.pid, SIGTERM) }
        #expect(SystemActions.quitTarget(for: [child]) == .init(processes: [child], isApp: false, name: "sleep"))
        #expect(SystemActions.quitTarget(for: [child, shell])?.processes == [shell])
        #expect(SystemActions.quitTarget(for: []) == nil)
        // Gone since it was shown, even if something else has its number now.
        var stale = child
        stale.started = 1
        #expect(SystemActions.quitTarget(for: [stale]) == nil)
        #expect(SystemActions.quitTarget(for: [process("/Applications/X.app/Contents/MacOS/X")]) == nil)
    }

    @MainActor @Test func `ends exactly the process that was picked`() async throws {
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let picked = try #require(ProcessList.process(child.processIdentifier))
        var impostor = picked
        impostor.started = 1
        let live = SystemActions(mode: .live)
        #expect(throws: ActionError.self) { try live.quit(impostor) }
        #expect(throws: ActionError.self) { try SystemActions(mode: .test(drives: [])).quit(picked) }
        #expect(child.isRunning)
        try live.quit(picked)
        for _ in 0 ..< 100 where child.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!child.isRunning)
    }

    @Test func `reads who blocks ejecting`() {
        let problem = SystemActions
            .ejectProblem(
                "Volume X on disk5s1 failed to unmount: dissented by PID 78304 (/bin/sleep)\nDissenter parent PPID 1 (/bin/zsh)"
            )
        #expect(problem.blocker == 78304)
        #expect(problem.message.contains("“sleep”"))
        #expect(SystemActions.ejectProblem("dissented by PID 0 (kernel)").blocker == nil)
        #expect(SystemActions.ejectProblem("?").blocker == nil)
    }

    @Test func `ejects a drive, and finds out who is in the way`() async throws {
        let folder = try TemporaryFolder(), name = "GGEZEject\(getpid())", mount = "/Volumes/" + name
        let image = folder.path + "/test.dmg"
        try #require(Command.runBlocking(
            "/usr/bin/hdiutil", ["create", "-size", "10m", "-fs", "APFS", "-volname", name, image], timeout: 60
        ).isSuccess)
        try #require(Command.runBlocking("/usr/bin/hdiutil", ["attach", "-nobrowse", image], timeout: 60).isSuccess)
        let child = Process()
        child.executableURL = URL(filePath: "/bin/sleep")
        child.arguments = ["60"]
        child.currentDirectoryURL = URL(filePath: mount)
        try child.run()
        defer { if child.isRunning { child.terminate() } }

        let found = OpenFiles.on(mount)
        #expect(found.items.contains { $0.pid == child.processIdentifier && $0.use == .workingFolder })
        let actions = SystemActions(mode: .test(drives: [mount]))
        var info = statfs()
        #expect(statfs(mount, &info) == 0)
        let identity = SystemActions.DriveIdentity(first: info.f_fsid.val.0, second: info.f_fsid.val.1)
        await #expect(throws: ActionError("This drive was disconnected or replaced.")) {
            try await actions.eject(mount, expected: .init(first: 0, second: 0))
        }
        await #expect(throws: ActionError("macOS says “sleep” is still using it.", blocker: child.processIdentifier)) {
            try await actions.eject(mount, expected: identity)
        }
        child.terminate()
        child.waitUntilExit()
        try await actions.eject(mount, expected: identity)
        #expect(!FileManager.default.fileExists(atPath: mount))
    }

    @Test func `test mode changes nothing`() async {
        let test = SystemActions(mode: .test(drives: ["/Volumes/GGEZTest"]))
        let item = StartupItem(label: "com.example", scope: .user, file: "/x.plist", program: "/x", start: .atLogin)
        await #expect(throws: ActionError.self) { try await test.setStartupItem(item, isOn: false, helper: nil) }
        await #expect(throws: ActionError.self) { try await test.eject(
            "/Volumes/Storage",
            expected: .init(first: 0, second: 0)
        ) }
        await #expect(throws: ActionError.self) { try await SystemActions(mode: .live).eject(
            "/",
            expected: .init(first: 0, second: 0)
        ) }
        await #expect(throws: ActionError.self) {
            try await test.deleteSnapshot(LocalSnapshot(id: UUID(), date: .now), helper: nil)
        }
    }

    /// Names with every trick, among them accents that merge with the quotation mark before them.
    @Test(arguments: [
        "/Users/o'neil/a \"b\" $(touch x)/h",
        "/a'\u{301};touch x;'/h",
        "/a\"\u{301} & x/h",
        "/a\\\u{301}\n`x`/h",
        "/ü/日本"
    ])
    func `the install script survives odd names`(_ source: String) throws {
        let script = HelperInstaller.installScript(source: source, requirement: "anchor apple and identifier \"a\"")
        #expect(HelperInstaller.isPlain(script))
        #expect(Command.runBlocking("/bin/sh", ["-n", "-c", script]).isSuccess)
        // Still in one piece after going through AppleScript.
        let copy = Command.runBlocking("/usr/bin/osascript", ["-e", "return \(HelperInstaller.literal(script))"])
        #expect(copy.text == script + "\n")
        // And the shell ends up with exactly the name it started from.
        let line = try #require(script.split(separator: "\n").first { $0.hasPrefix("source=") })
        let result = Command.runBlocking("/bin/sh", ["-c", line + "; printf %s \"$source\""])
        #expect(Array(result.text.utf8) == Array(source.utf8))
        #expect(Command.runBlocking("/bin/sh", ["-n", "-c", HelperInstaller.removeScript]).isSuccess)
        #expect(HelperInstaller.literal("a\\b\"c") == "\"a\\\\b\\\"c\"")
    }
}
