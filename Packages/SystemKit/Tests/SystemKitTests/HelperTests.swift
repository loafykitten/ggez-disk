import Foundation
@testable import HelperKit
@testable import HelperServer
@testable import ProcessKit
import Synchronization
import Testing

struct HelperTests {
    /// This test program's own signature, whatever it is, so it accepts itself and nothing else.
    private static let own: String = {
        var code: SecCode?, fixed: SecStaticCode?, requirement: SecRequirement?, text: CFString?
        SecCodeCopySelf([], &code)
        SecCodeCopyStaticCode(code!, [], &fixed)
        SecCodeCopyDesignatedRequirement(fixed!, [], &requirement)
        SecRequirementCopyString(requirement!, [], &text)
        return text! as String
    }()

    private final class Setup {
        let listener = NSXPCListener.anonymous()
        let server: HelperListener
        let client: HelperClient

        init(clientMustBe: String = HelperTests.own, serverMustBe: String = HelperTests.own) {
            server = HelperListener(requirement: clientMustBe) {}
            server.start(listener)
            client = HelperClient(
                requirement: serverMustBe, connection: NSXPCConnection(listenerEndpoint: listener.endpoint)
            )
        }

        deinit {
            client.close()
            listener.invalidate()
        }
    }

    @Test func `answers the app`() async throws {
        let setup = Setup()
        #expect(try await setup.client.run(.version, as: Int.self) == Helper.version)
        let ports: Inspection<ListeningPort> = try await setup.client.run(.listeners)
        #expect(ports.hiddenProcesses >= 0)
    }

    @Test func `turns away a program with another signature`() async {
        let stranger = "identifier \"com.example.other\" and anchor apple"
        await #expect(throws: (any Error).self) {
            try await Setup(clientMustBe: stranger).client.run(.version, as: Int.self)
        }
        await #expect(throws: (any Error).self) {
            try await Setup(serverMustBe: stranger).client.run(.version, as: Int.self)
        }
    }

    @Test func `passes on what went wrong`() async {
        let setup = Setup()
        await #expect(throws: HelperError("That snapshot isn't there any more.")) {
            try await setup.client.run(.deleteSnapshot(id: UUID()), as: Bool.self)
        }
        await #expect(throws: HelperError("No recording is running.")) {
            try await setup.client.run(.stopRecording, as: WriteTrace.self)
        }
    }

    @Test func `only real mount points`() {
        #expect(HelperJobs.isMountPoint("/"))
        #expect(!HelperJobs.isMountPoint("/usr"))
        #expect(!HelperJobs.isMountPoint("/nowhere"))
        #expect(!HelperJobs.isMountPoint(""))
    }

    @Test func `startup items are found by their label, and Apple's are off limits`() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ggez-daemons-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for label in ["com.example.one", "com.apple.fake", Helper.label] {
            let data = try PropertyListSerialization.data(fromPropertyList: ["Label": label], format: .xml, options: 0)
            try data.write(to: folder.appending(path: "file-\(label).plist"))
        }
        let elsewhere = folder.appending(path: "target")
        try PropertyListSerialization.data(fromPropertyList: ["Label": "com.example.link"], format: .xml, options: 0)
            .write(to: elsewhere)
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "link.plist"),
            withDestinationURL: elsewhere
        )

        let jobs = HelperJobs(daemonFolder: folder.path)
        #expect(try jobs.daemonFile("com.example.one") == folder.path + "/file-com.example.one.plist")
        for label in [
            "com.apple.fake",
            "COM.APPLE.fake",
            Helper.label,
            "com.example.link",
            "com.example.two",
            "",
            "-k",
            "a/b",
            "a b",
        ] {
            #expect(throws: HelperError.self) { try jobs.daemonFile(label) }
        }
    }

    @Test func `measures a folder, counting files with two names once`() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ggez-measure-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data(repeating: 1, count: 1 << 20).write(to: folder.appending(path: "a"))
        try FileManager.default.linkItem(at: folder.appending(path: "a"), to: folder.appending(path: "b"))
        try FileManager.default.createSymbolicLink(
            at: folder.appending(path: "c"),
            withDestinationURL: URL(filePath: "/usr")
        )
        let size = FolderSize.measure(folder.path)
        #expect(size.items == 4)
        #expect(size.allocated >= 1 << 20 && size.allocated < 3 << 19)
        #expect(size.unreadable == 0)
    }

    @Test func `measuring as root doesn't follow links on the way`() throws {
        let folder = try TemporaryFolder()
        try folder.write("real/inside/file", Data(repeating: 1, count: 100_000))
        try FileManager.default.createSymbolicLink(
            atPath: folder.path + "/link",
            withDestinationPath: folder.path + "/real"
        )
        let base = try #require(realpath(folder.path, nil).map { String(cString: $0) })
        #expect(FolderSize.measure(base + "/real/inside", refusesLinks: true).allocated >= 100_000)
        #expect(FolderSize.measure(base + "/link/inside", refusesLinks: true) == FolderSize(
            path: base + "/link/inside",
            unreadable: 1
        ))
    }

    @Test func `nothing is recorded for an app that's gone`() async throws {
        let session = HelperSession(jobs: HelperJobs())
        session.end()
        let answer = await withCheckedContinuation { continuation in
            session.perform((try? JSONEncoder().encode(HelperJob.startRecording)) ?? Data()) { data, problem in
                continuation.resume(returning: (data, problem))
            }
        }
        #expect(answer.0 == nil)
        #expect(try JSONDecoder()
            .decode(HelperError.self, from: #require(answer.1)) == HelperError("The app disconnected."))
    }

    /// The rule against debuggable copies, tried on real programs signed with and without that right.
    @Test func `a program that can be debugged is turned away`() throws {
        let folder = try TemporaryFolder()
        try folder.write("rights.plist", PropertyListSerialization.data(
            fromPropertyList: ["com.apple.security.get-task-allow": true], format: .xml, options: 0
        ))
        let rule = "!(entitlement[\"com.apple.security.get-task-allow\"] exists)"
        for (name, arguments) in [("open", ["--entitlements", folder.path + "/rights.plist"]), ("closed", [])] {
            let program = folder.path + "/" + name
            try FileManager.default.copyItem(atPath: "/usr/bin/true", toPath: program)
            #expect(Command.runBlocking("/usr/bin/codesign", ["-f", "-s", "-"] + arguments + [program]).isSuccess)
            #expect(Command.runBlocking("/usr/bin/codesign", ["--verify", "-R=" + rule, program])
                .isSuccess == (name == "closed"))
        }
        #expect(CodeIdentity.requirement(identifier: "a", team: "ABCDE12345")?.hasSuffix(rule) == true)
    }

    @Test func `measuring stays with the folder it opened`() throws {
        let folder = try TemporaryFolder()
        for index in 0 ..< 40 {
            try folder.write("a/\(index)/file", Data(repeating: 1, count: 5000))
        }
        try folder.write("elsewhere/big", Data(repeating: 1, count: 3_000_000))
        let path = folder.path, count = Mutex(0)
        // Swapped for a link while it's being walked. The check for cancelling comes at the right moment.
        let size = FolderSize.measure(path + "/a") {
            if count.withLock({ $0 += 1; return $0 }) == 1 {
                rename(path + "/a", path + "/moved")
                symlink(path + "/elsewhere", path + "/a")
            }
            return false
        }
        #expect(size.items == 81)
        #expect(size.allocated < 1_000_000)
        #expect(size.unreadable == 0)
        // Many levels need neither much stack nor too many open files.
        var deep = path + "/deep"
        for _ in 0 ..< 400 {
            deep += "/d"
        }
        try FileManager.default.createDirectory(atPath: deep, withIntermediateDirectories: true)
        let whole = FolderSize.measure(path + "/deep")
        #expect(whole.items == 401)
        #expect(whole.unreadable == 0)
    }

    @Test func `records until it's stopped`() throws {
        let line = "13:07:51.0  WrData[A]  D=0x1  B=0x10 /dev/disk3s1  file   0.000468 W dd.1"
        let recorder = try TraceRecorder(
            program: "/bin/sh",
            arguments: ["-c", "echo '\(line)'; echo '\(line)'; exec sleep 60"]
        )
        Thread.sleep(forTimeInterval: 0.5)
        #expect(recorder.stop().entries == [.init(process: "dd", name: "file", bytes: 32)])
    }

    @Test func `team IDs can't smuggle in a rule`() {
        #expect(CodeIdentity.requirement(identifier: "a", team: "ABCDE12345") != nil)
        #expect(CodeIdentity.requirement(identifier: "a", team: "ABCDE1234\"") == nil)
        #expect(CodeIdentity.requirement(identifier: "a", team: "") == nil)
    }
}
