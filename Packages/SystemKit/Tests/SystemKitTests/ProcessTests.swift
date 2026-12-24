import Darwin
import Foundation
@testable import ProcessKit
import Testing

struct ProcessTests {
    @Test func `finds itself, with a start time and parent`() throws {
        let me = try #require(ProcessList.current().first { $0.pid == getpid() })
        #expect(me.parent == getppid())
        #expect(me.user == getuid())
        #expect(me.started != nil)
        #expect(!me.path.isEmpty)
    }

    @Test func `helper programs are counted with their app`() {
        let process = RunningProcess(
            pid: 1, parent: 1, user: 501, name: "Web Helper",
            path: "/Applications/Some App.app/Contents/Frameworks/Web Helper.app/Contents/MacOS/Web Helper",
            started: nil
        )
        #expect(process.appPath == "/Applications/Some App.app")
        #expect(process.displayName == "Some App")
    }

    @Test func `reads the command line`() {
        #expect(ProcessList.arguments(of: getpid()) == ProcessInfo.processInfo.arguments)
        var bytes: [UInt8] = [2, 0, 0, 0]
        bytes += Array("/bin/x\0\0\0\0one\0two words\0HOME=/secret\0".utf8)
        #expect(ProcessList.arguments(in: bytes[...]) == ["one", "two words"])
        #expect(ProcessList.arguments(in: [9, 0]) == [])
        #expect(ProcessList.arguments(in: [5, 0, 0, 0, 65, 0, 66][...]) == ["B"])
    }

    @Test func `finds a deleted file that is still open, and its real size`() throws {
        let folder = FileManager.default.temporaryDirectory
        let path = folder.appending(path: "ggez-deleted-\(UUID())").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_EXCL, 0o600)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let bytes = [UInt8](repeating: 7, count: 1 << 20)
        #expect(write(descriptor, bytes, bytes.count) == bytes.count)
        // Mostly a hole, so its length says little about its size.
        ftruncate(descriptor, 1 << 30)
        fsync(descriptor)
        var info = stat()
        fstat(descriptor, &info)
        unlink(path)

        let found = try #require(OpenFiles.deleted().items.first { $0.fileID == info.st_ino && $0.pid == getpid() })
        #expect(found.length == 1 << 30)
        #expect(found.allocated >= 1 << 20)
        #expect(found.allocated < 1 << 25)
        #expect(found.use == .writing)
    }

    @Test func `finds the port it listens on, and tells local from open`() throws {
        for (address, isLocal) in [(INADDR_LOOPBACK, true), (INADDR_ANY, false)] {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            try #require(descriptor >= 0)
            defer { close(descriptor) }
            var name = sockaddr_in()
            name.sin_family = sa_family_t(AF_INET)
            name.sin_addr.s_addr = address.bigEndian
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            withUnsafeMutablePointer(to: &name) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    #expect(bind(descriptor, $0, length) == 0)
                    #expect(listen(descriptor, 1) == 0)
                    #expect(getsockname(descriptor, $0, &length) == 0)
                }
            }
            let port = name.sin_port.byteSwapped
            let found = try #require(Ports.listening().items.first { $0.port == port && $0.pid == getpid() })
            #expect(found.transport == .tcp)
            #expect(found.isLocalOnly == isLocal)
        }
    }

    @Test func `not being able to look isn't finding nothing`() {
        #expect(OpenFiles.on("/Volumes/No Such Drive").hasFailed)
        #expect(!OpenFiles.on("/").hasFailed)
    }

    @Test func `measures its own use`() throws {
        let before = try #require(Usage.usage(of: getpid()))
        var sum = 0.0
        let end = Date.now.addingTimeInterval(0.2)
        while Date.now < end {
            sum += sin(sum + 1)
        }
        let after = try #require(Usage.usage(of: getpid()))
        // Other tests run at the same time, so only the lower end is certain.
        #expect(after.cpu - before.cpu > 100_000_000)
        #expect(after.memory > 1_000_000)
    }
}

struct CommandTests {
    @Test func `returns output and status`() {
        let output = Command.runBlocking("/bin/echo", ["$HOME; hi"])
        #expect(output.isSuccess)
        #expect(output.text == "$HOME; hi\n")
        #expect(!Command.runBlocking("/usr/bin/false", []).isSuccess)
        #expect(!Command.runBlocking("/no/such/tool", []).isSuccess)
        #expect(Command.runBlocking("/bin/sh", ["-c", "exit 7"]).status == 7)
        #expect(Command.runBlocking("/bin/sh", ["-c", "kill -9 $$"]).status == -9)
        #expect(Command.runBlocking("/bin/sh", ["-c", "echo no >&2; pwd; echo $PATH"]).errors == "no\n")
        #expect(Command.runBlocking("/bin/sh", ["-c", "pwd; env | wc -l"]).text.hasPrefix("/\n"))
    }

    @Test func `stops a tool that closed its output and hangs`() {
        let started = Date.now
        let output = Command.runBlocking("/bin/sh", ["-c", "exec >&- 2>&-; exec sleep 30"], timeout: 0.3)
        #expect(output.didTimeOut)
        #expect(Date.now.timeIntervalSince(started) < 5)
    }

    @Test func `stops a tool that hangs`() {
        let started = Date.now
        let output = Command.runBlocking("/bin/sleep", ["30"], timeout: 0.3)
        #expect(output.didTimeOut)
        #expect(Date.now.timeIntervalSince(started) < 5)
    }

    @Test func `asks launchd without guessing`() {
        #expect(LaunchControl.isLoaded("gui/\(getuid())/com.example.not.there") == false)
        #expect(LaunchControl.isLoaded("gui/\(getuid())/com.apple.Finder") == true)
        #expect(LaunchControl.isLoaded("nonsense") == nil)
    }

    /// More than there are threads to go around, each needing its output read.
    @Test func `many at once don't wait for each other`() async {
        let count = await withTaskGroup(of: Bool.self) { group in
            for _ in 0 ..<
                150
            {
                group.addTask { await Command.run("/bin/sh", ["-c", "sleep 0.1; echo ok"]).text == "ok\n" }
            }
            return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
        }
        #expect(count == 150)
    }

    @Test func `a child that keeps the output open doesn't hold us up`() {
        let started = Date.now
        let output = Command.runBlocking("/bin/sh", ["-c", "sleep 30 & echo hi"], timeout: 1)
        #expect(output.text == "hi\n")
        #expect(Date.now.timeIntervalSince(started) < 5)
    }

    @Test func `a lot of output doesn't block`() {
        let output = Command.runBlocking("/usr/bin/seq", ["1", "300000"])
        #expect(output.isSuccess)
        #expect(output.text.hasSuffix("300000\n"))
    }
}

struct WriteTraceTests {
    private static func entry(_ line: String) -> WriteTrace.Entry? {
        WriteTally.parse(line)
    }

    /// Real lines from macOS 27.3.1.
    @Test func `reads opened files`() {
        #expect(Self.entry(
            "13:07:37.284406  open              F=4        (RWC_T__________)  absolute.bin                         0.000076   dd.1090880"
        ) == .init(process: "dd", name: "absolute.bin", bytes: 0))
        #expect(Self.entry(
            "13:07:37.336861  open              F=3        (_WC_T______X___)  sub folder/relative file.txt "
                + "        0.000093   Python.1090884"
        ) == .init(process: "Python", name: "sub folder/relative file.txt", bytes: 0))
        #expect(Self.entry(
            "13:07:44.060498  open              F=4        (R_____N____X___)  /private/tmp/x                       0.000020   rm.1091128"
        ) == nil)
        #expect(Self.entry(
            "13:07:44.060498  open              [  2]           (_WC____________)  /private/tmp/x                  0.000020   rm.1091128"
        ) == nil)
    }

    @Test func `reads written data`() {
        #expect(Self.entry(
            "13:07:51.004638    WrData[A]       D=0x041a1e90  B=0x100000 /dev/disk3s1  absolute.bin             0.000468 W dd.1091300"
        ) == .init(process: "dd", name: "absolute.bin", bytes: 1 << 20))
        #expect(Self.entry(
            "13:07:51.031581    WrData[S]       D=0x011c4927  B=0x4a000  /dev/disk3s1  sub folder/a 1.500000 b.txt "
                + " 0.000097 W Web Content (Beta).1091304"
        ) == .init(process: "Web Content (Beta)", name: "sub folder/a 1.500000 b.txt", bytes: 0x4A000))
        // Relative to an open folder, or to the working folder.
        #expect(Self.entry("13:07:44.0  openat  F=4  (_WC____________)  [5]/x y                 0.000020   rm.1")?
            .name == "x y")
        #expect(Self.entry("13:07:44.0  openat  F=4  (_WC____________)  [-2]//private/tmp/x      0.000020   rm.1")?
            .name == "/private/tmp/x")
        #expect(Self
            .entry("13:07:44.0  openat  [102]  (_WC____________)  x                      0.000020   rm.1") == nil)
        // Without a name there's nothing to say.
        #expect(Self
            .entry(
                "13:07:49.306434    WrData[S]       D=0x00034099  B=0x5a     /dev/disk3s1       0.000097 W OBS.12"
            ) ==
            nil)
    }

    @Test(arguments: [
        "",
        " ",
        "x",
        "13:07:49.306434  open",
        "13:07:49.306434  open  F=3 (_W)",
        "a  WrData[A]  B=0x",
        ".1",
        "  .  ."
    ])
    func `survives nonsense`(_ line: String) {
        #expect(Self.entry(line) == nil)
    }

    @Test func `adds up and stays small`() {
        var tally = WriteTally(limit: 2)
        for name in ["a", "a", "b", "c"] {
            tally.add("13:07:51.0  WrData[A]  D=0x1  B=0x10 /dev/disk3s1  \(name)   0.000468 W dd.1")
        }
        #expect(tally.trace.isTruncated)
        #expect(tally.trace.entries == [
            .init(process: "dd", name: "a", bytes: 32),
            .init(process: "dd", name: "b", bytes: 16),
        ])
    }
}
