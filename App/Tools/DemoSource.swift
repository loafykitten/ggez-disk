// Nothing but sample data.
// swiftlint:disable file_length type_body_length
import FileOps
import Foundation
import ProcessKit
import SystemKit

/// Made-up answers for tests and screenshots, so nobody's real apps and files are ever shown.
nonisolated struct DemoSource: SystemSource {
    let hasHelper: Bool

    private static let giga: Int64 = 1_000_000_000
    private static let home = NSHomeDirectory()

    private static func ago(_ days: Double) -> Date {
        // Whole minutes, so pictures taken seconds apart look the same.
        Date(timeIntervalSinceReferenceDate: ((Date.now.timeIntervalSinceReferenceDate - days * 86400) / 60)
            .rounded() * 60)
    }

    static func name(of id: String) -> String {
        [
            "com.example.pixel": "Pixel Studio", "com.example.notely": "Notely", "com.example.harbor": "Harbor",
            "com.example.oldrecorder": "com.example.oldrecorder",
            "com.example.call": "Callsign", "com.apple.Terminal": "Terminal",
        ][id] ?? id
    }

    private static func process(
        _ pid: Int32,
        _ name: String,
        app: String? = nil,
        path: String? = nil,
        user: UInt32 = getuid(),
        parent: Int32 = 1
    ) -> RunningProcess {
        RunningProcess(
            pid: pid, parent: parent, user: user, name: name,
            path: path ?? app.map { "/Applications/\($0).app/Contents/MacOS/\(name)" } ?? "/opt/homebrew/bin/\(name)",
            started: UInt64(pid)
        )
    }

    private static let pixel = process(410, "Pixel Studio", app: "Pixel Studio")
    private static let shell = process(520, "zsh", path: "/bin/zsh")
    private static let node = process(610, "node", parent: 520)
    private static let postgres = process(615, "postgres")
    private static let call = process(700, "Callsign", app: "Callsign")
    private static let browser = process(710, "Skipper", app: "Skipper")
    private static let spotlight = process(
        95,
        "mds_stores",
        path: "/System/Library/Frameworks/CoreServices.framework/mds_stores",
        user: 0
    )

    private func file(
        _ process: RunningProcess,
        _ path: String,
        _ use: OpenFile.Use,
        _ size: Int64,
        id: UInt64
    ) -> OpenFile {
        OpenFile(pid: process.pid, path: path, use: use, device: 5, fileID: id, allocated: size, length: size)
    }

    func openFiles(on mount: String) async -> Inspection<OpenFile> {
        var items = [
            file(Self.pixel, mount + "/Projects/Poster/poster.pxl", .writing, 2_400_000_000, id: 1),
            file(Self.pixel, mount + "/Projects/Poster/textures.cache", .writing, 800_000_000, id: 2),
            file(Self.shell, mount + "/Projects", .workingFolder, 0, id: 3),
        ]
        var processes = [Self.pixel, Self.shell]
        if hasHelper {
            items.append(file(
                Self.spotlight,
                mount + "/.Spotlight-V100/Store-V2/store.db",
                .writing,
                40_000_000,
                id: 4
            ))
            processes.append(Self.spotlight)
        }
        return Inspection(items: items, processes: processes, hiddenProcesses: hasHelper ? 0 : 214)
    }

    func deletedFiles() async -> Inspection<OpenFile> {
        Inspection(items: [
            file(Self.browser, Self.home + "/Downloads/Holiday film.mov", .open, 14 * Self.giga, id: 10),
            file(Self.pixel, "/private/tmp/scratch-0001", .writing, 3 * Self.giga, id: 11),
            file(Self.pixel, "/private/tmp/scratch-0002", .writing, 2_100_000_000, id: 12),
            file(Self.postgres, "/opt/homebrew/var/postgres/pg_wal/000000010000", .writing, 16_777_216, id: 13),
        ], processes: [Self.browser, Self.pixel, Self.postgres], hiddenProcesses: hasHelper ? 0 : 214)
    }

    func listeners() async -> Inspection<ListeningPort> {
        var ports: [ListeningPort] = [
            .init(pid: 610, port: 3000, transport: .tcp, address: "127.0.0.1"), .init(
                pid: 615,
                port: 5432,
                transport: .tcp,
                address: "127.0.0.1"
            ),
            .init(pid: 615, port: 5432, transport: .tcp, address: "::1"), .init(
                pid: 610,
                port: 8080,
                transport: .tcp,
                address: ""
            ),
            .init(pid: 700, port: 6463, transport: .tcp, address: "127.0.0.1"),
            .init(pid: 700, port: 50012, transport: .udp, address: ""),
        ]
        var processes = [Self.node, Self.postgres, Self.call]
        if hasHelper {
            ports.append(.init(pid: 88, port: 22, transport: .tcp, address: ""))
            processes.append(Self.process(88, "sshd", path: "/usr/sbin/sshd", user: 0))
        }
        return Inspection(items: ports, processes: processes, hiddenProcesses: hasHelper ? 0 : 214)
    }

    func details(of process: RunningProcess) async -> ProcessDetails {
        switch process.pid {
        case 610: ProcessDetails(
                arguments: ["node", "server.js", "--watch"],
                folder: Self.home + "/Developer/garden-shop",
                ancestors: ["zsh", "Terminal"]
            )
        case 700: ProcessDetails(
                folder: "/Users/someone/Library/Application Support/Callsign/modules/renderer/current/Callsign Helper (Renderer).app"
            )
        case 615: ProcessDetails(
                arguments: ["postgres", "-D", "/opt/homebrew/var/postgres"],
                folder: "/opt/homebrew/var/postgres",
                ancestors: []
            )
        default: ProcessDetails()
        }
    }

    func sleepBlockers() async -> [SleepBlocker] {
        [
            SleepBlocker(
                id: 1,
                pid: 700,
                through: nil,
                effect: .display,
                reason: "Video call in progress",
                since: Self.ago(0.05)
            ),
            SleepBlocker(
                id: 2,
                pid: 700,
                through: "coreaudiod",
                effect: .system,
                reason: "com.apple.audio.BuiltIn",
                since: Self.ago(0.05)
            ),
            SleepBlocker(
                id: 3,
                pid: 610,
                through: "caffeinate",
                effect: .system,
                reason: "caffeinate command-line tool",
                since: Self.ago(1.2)
            ),
        ]
    }

    func processes(_ pids: [Int32]) async -> [RunningProcess] {
        [Self.pixel, Self.shell, Self.node, Self.postgres, Self.call, Self.browser].filter { pids.contains($0.pid) }
    }

    func usage() async -> Inspection<ProcessUsage> {
        let time = Date.now.timeIntervalSinceReferenceDate
        func usage(
            _ process: RunningProcess,
            cpu: Double,
            memory: Double,
            writes: Double,
            watts: Double
        ) -> ProcessUsage {
            ProcessUsage(
                pid: process.pid, cpu: UInt64(time * cpu * 1e9), memory: UInt64(memory * 1_073_741_824),
                bytesWritten: UInt64(time * writes), energy: UInt64(time * watts * 1e9)
            )
        }
        var entries: [(RunningProcess, ProcessUsage)] = [
            (Self.pixel, 3.42, 9.6, 48_000_000, 11.2), (Self.browser, 0.61, 4.1, 900_000, 1.4), (
                Self.call,
                0.38,
                0.9,
                0,
                0.9
            ),
            (Self.process(711, "Skipper Helper", app: "Skipper"), 0.22, 1.7, 0, 0.3), (
                Self.node,
                0.09,
                0.4,
                20000,
                0.1
            ),
            (Self.postgres, 0.01, 0.2, 60000, 0.01), (Self.process(800, "Notely", app: "Notely"), 0.002, 0.3, 0, 0),
        ].map { ($0.0, usage($0.0, cpu: $0.1, memory: $0.2, writes: $0.3, watts: $0.4)) }
        if hasHelper { entries.append((
            Self.spotlight,
            usage(Self.spotlight, cpu: 0.47, memory: 0.5, writes: 5_000_000, watts: 0.8)
        )) }
        return Inspection(items: entries.map(\.1), processes: entries.map(\.0), hiddenProcesses: hasHelper ? 0 : 214)
    }

    /// Goes up and down a little, like a real one.
    func load(at step: Int) -> SystemLoad {
        let wave = sin(Double(step) / 6) * 0.12 + sin(Double(step) / 2.3) * 0.05
        return SystemLoad(
            cpu: 0.46 + wave, memoryUsed: Int64((25.8 + wave * 6) * 1_073_741_824), memoryTotal: 32 * 1_073_741_824,
            swapUsed: 2_400_000_000, pressure: .high
        )
    }

    func power() async -> PowerSample? {
        guard hasHelper else { return nil }
        let wave = sin(Date.now.timeIntervalSinceReferenceDate / 9) * 3
        return PowerSample(cpu: 14 + wave, gpu: 6.2, neural: 0, total: 20.2 + wave, heat: "Nominal")
    }

    func startupItems() async -> [StartupItem] {
        var update = StartupItem(
            label: "com.example.pixel.updater", scope: .user,
            file: Self.home + "/Library/LaunchAgents/com.example.pixel.updater.plist",
            program: "/Applications/Pixel Studio.app/Contents/Helpers/updater", start: .onSchedule, added: Self.ago(40),
            app: "/Applications/Pixel Studio.app"
        )
        (update.signature, update.runs) = (.developer(name: "Pixel Works Ltd", team: "ABCDE12345"), 38)
        var broken = StartupItem(
            label: "com.example.oldprinter.helper", scope: .system,
            file: "/Library/LaunchDaemons/com.example.oldprinter.helper.plist",
            program: "/Library/Printers/Old/helper", start: .atLogin, staysRunning: true, added: Self.ago(700)
        )
        broken.isProgramMissing = true
        var failing = StartupItem(
            label: "com.example.sync", scope: .user, file: Self.home + "/Library/LaunchAgents/com.example.sync.plist",
            program: "/usr/local/bin/sync-agent",
            start: .atLogin, staysRunning: true, added: Self.ago(3)
        )
        (failing.runs, failing.lastExit, failing.signature) = (2481, 78, .unnamed)
        var mine = StartupItem(
            label: "me.backup-notes", scope: .user, file: Self.home + "/Library/LaunchAgents/me.backup-notes.plist",
            program: "/bin/zsh",
            arguments: ["/bin/zsh", Self.home + "/bin/backup-notes.sh"], start: .onSchedule, added: Self.ago(120)
        )
        (mine.signature, mine.runs, mine.lastExit) = (.none, 6, 0)
        var harbor = StartupItem(
            label: "com.example.harbor.privhelper", scope: .system,
            file: "/Library/LaunchDaemons/com.example.harbor.privhelper.plist",
            program: "/Library/PrivilegedHelperTools/com.example.harbor.privhelper", start: .whenNeeded,
            added: Self.ago(210)
        )
        (harbor.signature, harbor.runs, harbor.pid) = (.developer(name: "Harbor Labs", team: "ABCDE12345"), 1, 340)
        var call = StartupItem(
            label: "com.example.call.agent", scope: .everyone,
            file: "/Library/LaunchAgents/com.example.call.agent.plist",
            program: "/Applications/Callsign.app/Contents/MacOS/agent", start: .atLogin, added: Self.ago(90),
            app: "/Applications/Callsign.app"
        )
        (call.signature, call.isOn) = (.developer(name: "Callsign Inc.", team: "ABCDE12345"), false)
        return [call, harbor, broken, update, failing, mine]
    }

    func backgroundItems() async -> [BackgroundItem]? {
        guard hasHelper else { return nil }
        return [
            BackgroundItem(
                id: "1",
                name: "Notely",
                developer: "Notely GmbH",
                kind: .loginItem,
                identifier: "com.example.notely",
                isOn: true,
                lastUse: Self.ago(0.3),
                user: 501
            ),
            BackgroundItem(
                id: "2",
                name: "Skipper",
                developer: "Skipper Foundation",
                kind: .app,
                identifier: "com.example.skipper",
                isOn: true,
                isBlocked: true,
                lastUse: Self.ago(12),
                user: 501
            ),
        ]
    }

    func timeline() async -> [SystemEvent] {
        [
            SystemEvent(
                date: Self.ago(0.1),
                kind: .app,
                change: .updated,
                title: "Pixel Studio",
                detail: "8.1 → 8.2",
                path: "/Applications/Pixel Studio.app"
            ),
            SystemEvent(
                date: Self.ago(0.2),
                kind: .system,
                change: .installed,
                title: "XProtectPlistConfigData",
                detail: "5341",
                isRoutine: true
            ),
            SystemEvent(
                date: Self.ago(1.1),
                noticedAfter: Self.ago(4),
                kind: .storage,
                change: .grew,
                title: "Macintosh HD",
                detail: "by 38.4 GB"
            ),
            SystemEvent(
                date: Self.ago(3),
                kind: .startupItem,
                change: .installed,
                title: "com.example.sync",
                path: Self.home + "/Library/LaunchAgents/com.example.sync.plist"
            ),
            SystemEvent(
                date: Self.ago(3.01),
                kind: .tool,
                change: .installed,
                title: "syncd",
                detail: "2.4.1 · Homebrew"
            ),
            SystemEvent(
                date: Self.ago(3.02),
                kind: .tool,
                change: .installed,
                title: "libevent",
                detail: "2.1.12 · Homebrew",
                isRoutine: true
            ),
            SystemEvent(
                date: Self.ago(5),
                noticedAfter: Self.ago(9),
                kind: .app,
                change: .removed,
                title: "Old Recorder",
                detail: "3.0",
                path: "/Applications/Old Recorder.app"
            ),
            SystemEvent(
                date: Self.ago(9),
                kind: .system,
                change: .installed,
                title: "macOS 27.3.1",
                detail: "Software Update"
            ),
            SystemEvent(
                date: Self.ago(16),
                kind: .settings,
                change: .updated,
                title: "/etc/hosts",
                detail: "",
                path: "/etc/hosts"
            ),
            SystemEvent(
                date: Self.ago(16.1),
                kind: .app,
                change: .installed,
                title: "Harbor",
                detail: "1.9 · Installer"
            ),
        ]
    }

    func crashes() async -> [ProblemReport] {
        func report(
            _ number: Int,
            _ kind: ProblemReport.Kind,
            _ name: String,
            _ version: String,
            _ days: Double,
            _ reason: String,
            _ detail: String,
            apple: Bool = false
        ) -> ProblemReport {
            ProblemReport(
                file: "/Library/Logs/DiagnosticReports/demo-\(number).ips", kind: kind, name: name, version: version,
                date: Self.ago(days), reason: reason, detail: detail, isFromApple: apple
            )
        }
        var reports = (0 ..< 9).map {
            report(
                $0,
                .crash,
                "Pixel Studio",
                "8.2",
                Double($0) * 0.4 + 0.2,
                "It used memory that wasn't its own",
                "EXC_BAD_ACCESS · SIGSEGV · in PixelRender"
            )
        }
        reports += [
            report(20, .hang, "Pixel Studio", "8.1", 8, "Stopped responding for a while", "Duration: 12.4s"),
            report(
                21,
                .overuse,
                "Skipper",
                "142.0",
                2,
                "Wrote an unusual amount to the drive",
                "Writes: 2147.50 MB over 281 seconds"
            ),
            report(
                22,
                .memory,
                "Pixel Studio",
                "8.2",
                1.5,
                "The Mac ran out of memory while this was using the most",
                "Memory pressure"
            ),
            report(
                23,
                .panic,
                "macOS",
                "27.3.1",
                11,
                "The whole Mac stopped and restarted",
                "panic(cpu 4 caller 0xfffffe0012): watchdog timeout",
                apple: true
            ),
            report(
                24,
                .overuse,
                "suggestd",
                "1",
                6,
                "Kept the processor busy for a long time",
                "CPU: 90 seconds",
                apple: true
            ),
        ]
        return reports.sorted { $0.date > $1.date }
    }

    func drives() async -> [PhysicalDrive] {
        [
            PhysicalDrive(
                id: "disk0", name: "APPLE SSD", capacity: 500 * Self.giga, isInternal: true, isSolidState: true,
                connection: "Built in",
                wear: .init(
                    percentUsed: 7,
                    spare: 100,
                    spareLimit: 99,
                    bytesWritten: 312_000 * Self.giga,
                    hoursOn: 4120,
                    errors: 0,
                    unsafeShutdowns: 31,
                    celsius: 41
                ),
                isFailing: false, volumes: ["Macintosh HD"]
            ),
            PhysicalDrive(
                id: "disk4", name: "Portable SSD", capacity: 2000 * Self.giga, isInternal: false, isSolidState: true,
                connection: "USB",
                link: .init(bitsPerSecond: 480_000_000, version: 2.1), volumes: ["Projects"]
            ),
            PhysicalDrive(
                id: "disk6", name: "Archive Drive", capacity: 4000 * Self.giga, isInternal: false, isSolidState: true,
                connection: "Thunderbolt or PCIe",
                wear: .init(
                    percentUsed: 93,
                    spare: 60,
                    spareLimit: 10,
                    bytesWritten: 2_100_000 * Self.giga,
                    hoursOn: 21800,
                    errors: 12,
                    unsafeShutdowns: 204,
                    celsius: 58
                ),
                isFailing: false, volumes: ["Archive"]
            ),
        ]
    }

    func backup() async -> BackupState? {
        BackupState(destinations: ["Time Capsule Drive"], history: .last(Self.ago(19), isComplete: true))
    }

    func snapshots() async -> [LocalSnapshot]? {
        [
            LocalSnapshot(id: UUID(uuidString: "00000000-0000-0000-0000-000000000001") ?? UUID(), date: Self.ago(1)),
            LocalSnapshot(id: UUID(uuidString: "00000000-0000-0000-0000-000000000002") ?? UUID(), date: Self.ago(2)),
        ]
    }

    func permissions() async -> Result<[PermissionGrant], Permissions.Problem> {
        func grant(
            _ service: String,
            _ client: String,
            _ days: Double,
            _ answer: PermissionGrant.Answer = .allowed
        ) -> PermissionGrant {
            PermissionGrant(
                service: "kTCCService" + service,
                client: client,
                isPath: client.hasPrefix("/"),
                answer: answer,
                changed: Self.ago(days),
                isSystemWide: false
            )
        }
        return .success([
            grant("SystemPolicyAllFiles", "com.example.harbor", 210), grant("Accessibility", "com.example.harbor", 210),
            grant("ScreenCapture", "com.example.oldrecorder", 640), grant("Microphone", "com.example.oldrecorder", 640),
            grant("Microphone", "com.example.call", 90), grant("Camera", "com.example.call", 90), grant(
                "ScreenCapture",
                "com.example.call",
                12,
                .denied
            ),
            grant("Photos", "com.example.pixel", 40, .limited), grant(
                "SystemPolicyDesktopFolder",
                "com.example.pixel",
                40
            ),
            grant("ListenEvent", "/usr/local/bin/keymapper", 300), grant("Calendar", "com.example.notely", 77), grant(
                "DeveloperTool",
                "com.apple.Terminal",
                400
            ),
        ])
    }

    func apps() async -> [InstalledApp] {
        func app(
            _ name: String,
            _ id: String,
            _ version: String,
            _ days: Double,
            _ kind: MachO.Architectures = .appleSilicon
        ) -> InstalledApp {
            InstalledApp(
                path: "/Applications/\(name).app",
                name: name,
                bundleID: id,
                version: version,
                architectures: kind,
                changed: Self.ago(days)
            )
        }
        return [
            app("Callsign", "com.example.call", "5.2.0", 9), app("Harbor", "com.example.harbor", "1.9", 16), app(
                "Notely",
                "com.example.notely",
                "12.1",
                44
            ),
            app("Old Mixer", "com.example.mixer", "2.0.3", 1900, .intel), app(
                "Pixel Studio",
                "com.example.pixel",
                "8.2",
                0.1
            ),
            app("Skipper", "com.example.skipper", "142.0", 2),
        ]
    }

    func related(to app: InstalledApp) async -> [RelatedItem] {
        let library = Self.home + "/Library/", id = app.bundleID ?? ""
        return [
            RelatedItem(
                path: library + "Containers/" + id,
                evidence: .certain,
                reason: "Named after the app's ID",
                size: 6_300_000_000
            ),
            RelatedItem(
                path: library + "Caches/" + id,
                evidence: .certain,
                reason: "Named after the app's ID",
                size: 1_200_000_000
            ),
            RelatedItem(
                path: library + "Preferences/\(id).plist",
                evidence: .certain,
                reason: "Named after the app's ID",
                size: 12288
            ),
            RelatedItem(
                path: library + "Application Support/" + app.name,
                evidence: .likely,
                reason: "Has the app's name",
                size: 840_000_000
            ),
            RelatedItem(
                path: library + "Group Containers/group.com.example",
                evidence: .shared,
                reason: "Shared with other apps of the same developer",
                size: 210_000_000
            ),
        ]
    }

    func size(of path: String) async -> FolderSize {
        let sizes: [String: Int64] =
            [
                "Callsign": 420_000_000,
                "Harbor": 1_900_000_000,
                "Notely": 310_000_000,
                "Old Mixer": 88_000_000,
                "Pixel Studio": 7_400_000_000,
                "Skipper": 610_000_000,
            ]
        let name = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        return FolderSize(path: path, allocated: sizes[name] ?? 0, items: 1)
    }

    func intelItems(in _: [InstalledApp]) async -> [IntelItem] {
        [
            IntelItem(path: "/Applications/Old Mixer.app", kind: .app),
            IntelItem(
                path: "/Applications/Callsign.app/Contents/Resources/bin/converter",
                kind: .part(of: "/Applications/Callsign.app")
            ),
            IntelItem(path: "/Library/Audio/Plug-Ins/VST3/Vintage Echo.vst3", kind: .plugin), IntelItem(
                path: "/usr/local/bin/oldtool",
                kind: .tool
            ),
        ]
    }

    // MARK: Recorder

    func freeSpace(at second: Int) -> Int64 {
        let used = second < 30 ? Double(second) * 0.5 : max(6.2, 15 - Double(second - 30) * 0.6)
        return 120 * Self.giga - Int64(used * 1e9)
    }

    /// Without the helper nobody knows who wrote what.
    var recordingShown: RecordingResult {
        var result = Self.recording
        guard !hasHelper else { return result }
        result.writers = nil
        for index in result.newFiles.indices {
            result.newFiles[index].writer = nil
        }
        for index in result.changedFiles.indices {
            result.changedFiles[index].writer = nil
        }
        return result
    }

    static var recording: RecordingResult {
        func file(_ path: String, _ size: Int64, _ writer: String) -> RecordingResult.File {
            .init(path: path, size: size, writer: writer)
        }
        let build = home + "/Developer/garden-shop/"
        let new = [
            file(build + "target/release/shop", 2_900_000_000, "ld"), file(
                "/Applications/Harbor.app/Contents/MacOS/Harbor",
                1_400_000_000,
                "installer"
            ),
            file(build + "target/release/deps/libcore.rlib", 1_100_000_000, "rustc"), file(
                home + "/.cargo/registry/cache/tokio.crate",
                420_000_000,
                "cargo"
            ),
            file(home + "/Library/Caches/Harbor/index.db", 180_000_000, "Harbor"), file(
                build + "target/release/deps/libserde.rlib",
                160_000_000,
                "rustc"
            ),
            file("/private/var/folders/x/T/build.log", 40_000_000, "cargo"),
        ]
        return RecordingResult(
            started: ago(0.02), ended: ago(0.02).addingTimeInterval(154), newFiles: new,
            changedFiles: [
                file(home + "/Library/Preferences/com.example.harbor.plist", 8192, "cfprefsd"),
                file(home + "/.cargo/.package-cache", 0, "cargo"),
            ],
            goneCount: 1284, freeSpace: (0 ..< 155).map(DemoSource(hasHelper: true).freeSpace), isIncomplete: false,
            writers: [
                .init(name: "ld", bytesWritten: 3_000_000_000, newFiles: 1, newSize: 2_900_000_000), .init(
                    name: "installer",
                    bytesWritten: 1_500_000_000,
                    newFiles: 1,
                    newSize: 1_400_000_000
                ),
                .init(name: "rustc", bytesWritten: 9_800_000_000, newFiles: 2, newSize: 1_260_000_000), .init(
                    name: "cargo",
                    bytesWritten: 700_000_000,
                    newFiles: 2,
                    newSize: 460_000_000
                ),
                .init(name: "kernel_task", bytesWritten: 90_000_000, newFiles: 0, newSize: 0),
            ]
        )
    }

    // MARK: Archives

    static var archives: ([Archive], [UUID: ArchiveReport]) {
        func archive(
            _ name: String,
            _ path: String,
            _ files: Int,
            _ size: Int64,
            _ days: Double,
            checked: Double?,
            intact: Bool?
        ) -> Archive {
            Archive(
                name: name, path: path, drive: nil, placeOnDrive: "", remembered: ago(days), checked: checked.map(ago),
                fileCount: files, size: size, wasIntact: intact
            )
        }
        let photos = archive(
            "Photos 2019",
            "/Volumes/Archive/Photos 2019",
            18231,
            212 * giga,
            400,
            checked: 0.01,
            intact: false
        )
        let film = archive(
            "Wedding Film",
            "/Volumes/Archive/Wedding Film",
            412,
            890 * giga,
            210,
            checked: 30,
            intact: true
        )
        let papers = archive(
            "Tax Papers",
            home + "/Documents/Tax Papers",
            96,
            240_000_000,
            5,
            checked: nil,
            intact: nil
        )
        return ([papers, film, photos], [photos.id: ArchiveReport(problems: [
            .init(path: "June/IMG_2231.HEIC", kind: .damaged), .init(path: "June/IMG_2232.HEIC", kind: .damaged), .init(
                path: "Best of/list.txt",
                kind: .edited
            ),
        ], intact: 18228, added: 2)])
    }
}

// swiftlint:enable type_body_length
