import Foundation
@testable import HelperKit
@testable import HelperServer
@testable import ProcessKit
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
        await #expect(throws: HelperError("That isn't a snapshot's date.")) {
            try await setup.client.run(.deleteSnapshot(date: "2026-12-24-130703; rm"), as: Bool.self)
        }
        await #expect(throws: HelperError("No recording is running.")) {
            try await setup.client.run(.stopRecording, as: WriteTrace.self)
        }
    }

    @Test(arguments: ["2026-12-24-130703"]) func `accepts snapshot dates`(_ text: String) {
        #expect(HelperJobs.isSnapshotDate(text))
    }

    @Test(arguments: ["", "/", "2026-12-24", "2026-12-24-130703 ", "-2026-12-24-13070", "2026-12-24-130703\n"])
    func `refuses anything else`(_ text: String) {
        #expect(!HelperJobs.isSnapshotDate(text))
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
