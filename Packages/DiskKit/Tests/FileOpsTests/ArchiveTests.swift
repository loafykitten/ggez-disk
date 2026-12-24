import Darwin
@testable import FileOps
import Foundation
import Testing

struct ArchiveTests {
    private final class Setup {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appending(path: "ggez-archive-\(UUID())")
        var data: String {
            base.path + "/data"
        }

        var checker: ArchiveChecker {
            ArchiveChecker(folder: base.appending(path: "saved"))
        }

        init() throws {
            for (name, text) in ["a.txt": "one", "sub/b.txt": "two", "sub/c.txt": "three", "sub/.DS_Store": "x"] {
                try write(name, text)
            }
        }

        func write(_ name: String, _ text: String) throws {
            let url = URL(filePath: data + "/" + name)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(text.utf8).write(to: url)
        }

        deinit { try? FileManager.default.removeItem(at: base) }
    }

    @Test func intactStaysIntact() throws {
        let setup = try Setup()
        let archive = try setup.checker.remember(setup.data)
        #expect(archive.fileCount == 3)
        #expect(archive.size == 11)
        try setup.write("sub/.DS_Store", "changed")
        let report = try setup.checker.check(archive, at: setup.data)
        #expect(report == ArchiveReport(intact: 3))
        let saved = try #require(setup.checker.archives().first)
        #expect(saved.wasIntact == true)
        #expect(saved.checked != nil)
        let mode = try FileManager.default
            .attributesOfItem(atPath: setup.base.path + "/saved")[.posixPermissions] as? Int
        #expect(mode == 0o700)
        setup.checker.forget(saved)
        #expect(setup.checker.archives().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.base.path + "/saved").isEmpty)
    }

    @Test func tellsDamageFromEditing() throws {
        let setup = try Setup()
        let archive = try setup.checker.remember(setup.data)
        // Other contents behind the same date: what a failing drive does.
        var info = stat()
        #expect(stat(setup.data + "/a.txt", &info) == 0)
        try setup.write("a.txt", "0ne")
        var times = [timeval(tv_sec: 0, tv_usec: 0), timeval()]
        _ = times.withUnsafeMutableBufferPointer { _ in
            [info.st_atimespec, info.st_mtimespec].withUnsafeBufferPointer { utimensat(
                AT_FDCWD,
                setup.data + "/a.txt",
                $0.baseAddress,
                0
            ) }
        }
        try setup.write("sub/b.txt", "twO")
        try FileManager.default.removeItem(atPath: setup.data + "/sub/c.txt")
        try setup.write("new.txt", "new")
        let report = try setup.checker.check(archive, at: setup.data)
        #expect(Set(report.problems.map { "\($0.path) \($0.kind)" }) == [
            "a.txt damaged",
            "sub/b.txt edited",
            "sub/c.txt missing",
        ])
        #expect(report.added == 1)
        #expect(!report.isIntact)
        #expect(setup.checker.archives().first?.wasIntact == false)
        #expect(setup.checker.archives().first?.added == 1)
    }

    /// An accent at the start of a name merges with the slash before it, as far as Swift is concerned.
    @Test func namesThatStartWithAnAccentAreTheirOwn() throws {
        let setup = try Setup()
        try setup.write("x", "abc")
        try setup.write("\u{301}x", "def")
        let archive = try setup.checker.remember(setup.data)
        #expect(archive.fileCount == 5)
        let names = try #require(setup.checker.records(of: archive)).map { Array($0.path.utf8) }
        #expect(names.contains(Array("\u{301}x".utf8)))
        try FileManager.default.removeItem(atPath: setup.data + "/\u{301}x")
        let report = try setup.checker.check(archive, at: setup.data)
        #expect(report.intact == 4)
        #expect(report.problems.map(\.kind) == [.missing])
    }

    /// What the first version saved when two names collided.
    @Test func ambiguousOldChecksumsAreNotTrusted() throws {
        let setup = try Setup()
        let archive = try setup.checker.remember(setup.data)
        var records = try #require(setup.checker.records(of: archive))
        records.append(records[0])
        let encoder = PropertyListEncoder()
        let packed = try (encoder.encode(records) as NSData).compressed(using: .lzfse) as Data
        let name = try #require(FileManager.default.contentsOfDirectory(atPath: setup.base.path + "/saved")
            .first { $0.hasSuffix(".files") })
        try packed.write(to: setup.base.appending(path: "saved/" + name))
        #expect(throws: OperationError.self) { try setup.checker.check(archive, at: setup.data) }
    }

    @Test func aHalfFinishedRenewalKeepsTheOldChecksums() throws {
        let setup = try Setup()
        let archive = try setup.checker.remember(setup.data)
        try setup.write("a.txt", "0ne")
        // The new list is written, but the header can't be.
        let header = setup.base.path + "/saved/\(archive.id.uuidString).json"
        #expect(chflags(header, UInt32(UF_IMMUTABLE)) == 0)
        #expect(throws: OperationError.self) { try setup.checker.remember(setup.data, replacing: archive) }
        #expect(chflags(header, 0) == 0)
        let saved = try #require(setup.checker.archives().first)
        #expect(try setup.checker.check(saved, at: setup.data).problems.map(\.path) == ["a.txt"])
        // And a finished one leaves nothing behind.
        let renewed = try setup.checker.remember(setup.data, replacing: saved)
        #expect(try setup.checker.check(renewed, at: setup.data).isIntact)
        #expect(try FileManager.default.contentsOfDirectory(atPath: setup.base.path + "/saved").count == 2)
    }

    @Test func unreadableIsNotMissing() throws {
        let setup = try Setup()
        let archive = try setup.checker.remember(setup.data)
        chmod(setup.data + "/sub", 0)
        defer { chmod(setup.data + "/sub", 0o755) }
        let report = try setup.checker.check(archive, at: setup.data)
        #expect(report.problems.map(\.kind) == [.unreadable, .unreadable])
        #expect(throws: OperationError.self) { try setup.checker.remember(setup.data) }
    }

    @Test func refusesNothingAndFiles() throws {
        let setup = try Setup()
        #expect(throws: OperationError.missing) { try setup.checker.remember(setup.data + "/none") }
        #expect(throws: OperationError.self) { try setup.checker.remember(setup.data + "/a.txt") }
        let stopped = setup.checker
        stopped.cancel()
        #expect(throws: OperationError.cancelled) { try stopped.remember(setup.data) }
    }

    @Test func aCancelledCheckIsNotAResult() throws {
        let setup = try Setup()
        let archive = try setup.checker.remember(setup.data)
        let stopped = setup.checker
        stopped.cancel()
        #expect(throws: OperationError.cancelled) { try stopped.check(archive, at: setup.data) }
        #expect(setup.checker.archives().first?.checked == nil)
    }
}
