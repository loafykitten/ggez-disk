import Darwin
import DiskKit
@testable import FileOps
import Foundation
import Testing

extension OperationTests {
    struct MoveTests {
        private func move(
            _ item: FileItem, to destination: String, _ operations: FileOperations
        ) throws -> OperationResult.Outcome {
            let plan = try operations.planMove(of: [item], to: destination)
            if let problem = plan.problems.first { return problem.outcome }
            return operations.move(plan)[0].outcome
        }

        // MARK: Same drive

        @Test func sameDriveRenamesWithoutReplacing() throws {
            let space = try Workspace()
            try space.write("a.txt", "mine")
            try space.write("target/a.txt", "theirs")
            let outcome = try move(space.item("a.txt"), to: space.path("target"), space.operations())
            #expect(outcome == .movedOnSameDrive(to: space.path("target/a 2.txt")))
            #expect(space.read("target/a.txt") == "theirs")
            #expect(space.read("target/a 2.txt") == "mine")
        }

        @Test func aFolderCannotGoInsideItself() throws {
            let space = try Workspace()
            try space.write("folder/sub/a.txt")
            for destination in ["folder", "folder/sub"] {
                guard case .failed(.unsupported) = try move(
                    space.item("folder"), to: space.path(destination), space.operations()
                ) else { throw Failure("moved into itself") }
            }
            #expect(space.exists("folder/sub/a.txt"))
        }

        // MARK: Another drive

        @Test(arguments: ["GGEZTiny", "GGEZHfs", "GGEZExfat"])
        func copiesEverythingThenTrashesTheOriginal(drive: String) throws {
            let source = try Workspace(), target = try Workspace(on: drive)
            let big = try source.random("folder/big.bin", megabytes: 6)
            try source.write("folder/empty", "")
            try source.write("folder/sub/café 🧺.txt", "accents")
            try source.write("folder/cafe\u{301} 2.txt", "decomposed")
            var note = Array("keep me".utf8)
            setxattr(source.path("folder/big.bin"), "com.example.note", &note, note.count, 0, 0)
            try Data(repeating: 7, count: 300).write(to: URL(filePath: source.path("folder/big.bin/..namedfork/rsrc")))
            let hasLinks = drive != "GGEZExfat"
            if hasLinks { symlink("big.bin", source.path("folder/link")) }
            var times = [timeval(tv_sec: 1_000_000_000, tv_usec: 0), timeval(tv_sec: 1_000_000_000, tv_usec: 0)]
            utimes(source.path("folder/empty"), &times)

            let plan = try source.operations().planMove(of: [source.item("folder")], to: target.root)
            #expect(plan.warnings.isEmpty == hasLinks)
            let outcome = source.operations().move(plan)[0].outcome
            source.clean(outcome)
            guard case let .moved(to, trash) = outcome else { throw Failure("\(outcome)") }
            #expect(to == target.path("folder"))
            #expect(!source.exists("folder"))
            #expect(FileManager.default.fileExists(atPath: trash + "/big.bin"))

            #expect(try Data(contentsOf: URL(filePath: target.path("folder/big.bin"))) == big)
            #expect(target.read("folder/empty")?.isEmpty == true)
            #expect(target.read("folder/sub/café 🧺.txt") == "accents")
            #expect(target.read("folder/cafe\u{301} 2.txt") == "decomposed")
            #expect(target.read("folder/big.bin/..namedfork/rsrc")?.count == 300)
            var value = [UInt8](repeating: 0, count: 32)
            #expect(getxattr(target.path("folder/big.bin"), "com.example.note", &value, 32, 0, 0) == 7)
            var info = stat()
            stat(target.path("folder/empty"), &info)
            #expect(abs(info.st_mtimespec.tv_sec - 1_000_000_000) <= 2)
            if hasLinks {
                #expect(try FileManager.default
                    .destinationOfSymbolicLink(atPath: target.path("folder/link")) == "big.bin")
            }
            #expect(!target.names().contains { $0.hasPrefix(".ggez") })
            #expect(source.journal.unfinished().found.isEmpty)
        }

        @Test func linksCannotGoToExFAT() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZExfat")
            try source.write("folder/a.txt")
            symlink("a.txt", source.path("folder/link"))
            guard case .failed(.unsupported) = try move(
                source.item("folder"), to: target.root, source.operations()
            ) else { throw Failure("links were lost") }
            #expect(source.exists("folder/link"))
        }

        @Test func checksForRoomFirst() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            _ = try source.random("big.bin", megabytes: 40)
            do throws(OperationError) {
                _ = try source.operations().planMove(of: [scanned(source, "big.bin")], to: target.root)
                Issue.record("40 MB can't fit on a 30 MB drive")
            } catch {
                guard case .notEnoughSpace = error else { throw Failure("\(error)") }
            }
            #expect(target.names().isEmpty)
        }

        private func scanned(_ space: Workspace, _ name: String) -> FileItem {
            // swiftlint:disable:next force_try
            try! space.item(name)
        }

        @Test func sparseFilesStaySmall() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let file = open(source.path("sparse.img"), O_CREAT | O_RDWR, 0o600)
            ftruncate(file, 20 << 20)
            pwrite(file, "data", 4, 10 << 20)
            close(file)
            let outcome = try move(source.item("sparse.img"), to: target.root, source.operations())
            source.clean(outcome)
            guard case .moved = outcome else { throw Failure("\(outcome)") }
            var info = stat()
            stat(target.path("sparse.img"), &info)
            #expect(info.st_size == 20 << 20)
            #expect(info.st_blocks * 512 < 8 << 20)
        }

        // MARK: Bad timing

        @Test func sourceEditedDuringTheCopyCancelsTheMove() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let path = try source.write("folder/a.txt", "one")
            let operations = source.operations(at: .copied) { Workspace.overwrite(path, "two") }
            #expect(try move(source.item("folder"), to: target.root, operations) == .failed(.changed))
            #expect(source.read("folder/a.txt") == "two")
            #expect(target.names().isEmpty)
            #expect(source.journal.unfinished().found.isEmpty)
        }

        @Test func sourceEditedAfterTheCopyKeepsBoth() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let path = try source.write("folder/a.txt", "one")
            let operations = source.operations(at: .published) { Workspace.overwrite(path, "two") }
            guard case .copied = try move(source.item("folder"), to: target.root, operations)
            else { throw Failure("the original was removed") }
            #expect(source.read("folder/a.txt") == "two")
            #expect(target.read("folder/a.txt") == "one")
        }

        @Test func aWriteAfterTheLastCheckIsStillInTheTrash() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let path = try source.write("folder/a.txt", "one")
            let operations = source.operations(at: .committing) { Workspace.overwrite(path, "two") }
            let outcome = try move(source.item("folder"), to: target.root, operations)
            source.clean(outcome)
            guard case let .moved(_, trash) = outcome else { throw Failure("\(outcome)") }
            #expect(try String(contentsOfFile: trash + "/a.txt", encoding: .utf8) == "two")
        }

        @Test func aNameTakenDuringTheCopyIsNotReplaced() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZExfat")
            try source.write("a.txt", "mine")
            let path = target.path("a.txt")
            let operations = source.operations(at: .copied) {
                FileManager.default.createFile(atPath: path, contents: Data("theirs".utf8))
            }
            let outcome = try move(source.item("a.txt"), to: target.root, operations)
            source.clean(outcome)
            #expect(target.read("a.txt") == "theirs")
            #expect(target.read("a 2.txt") == "mine")
        }

        @Test func cancellingCleansUpAndKeepsTheOriginal() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZHfs")
            _ = try source.random("folder/big.bin", megabytes: 30)
            let box = OperationsBox()
            let operations = FileOperations(policy: TestDrives.policy, journal: source.journal, report: { progress in
                if progress.bytesDone > 10 << 20 { box.operations?.cancel() }
            }, hook: nil)
            box.operations = operations
            #expect(try move(source.item("folder"), to: target.root, operations) == .failed(.cancelled))
            #expect(source.exists("folder/big.bin"))
            #expect(target.names().isEmpty)
            #expect(source.journal.unfinished().found.isEmpty)
        }

        @Test func anInterruptedCopyGoesToTheTrash() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let id = UUID(), folder = Journal.Entry.folderName(.copying, id)
            try target.write(folder + "/half/a.txt", "half")
            try target.write(folder + "/someone else's.txt", "precious")
            let entry = try target.note(.copying, id: id, folder: folder, item: "half")
            let found = target.journal.unfinished().found
            #expect(found.map(\.entry) == [entry])
            try source.operations().discardUnfinishedCopy(found[0])
            #expect(target.names().isEmpty)
            let trash = "/Volumes/GGEZTiny/.Trashes/\(getuid())/" + folder
            #expect(try String(contentsOfFile: trash + "/someone else's.txt", encoding: .utf8) == "precious")
            try FileManager.default.removeItem(atPath: trash)
        }

        @Test func aForgedNoteIsIgnored() throws {
            let space = try Workspace()
            try space.write("precious/a.txt", "precious")
            for purpose in [Journal.Entry.Purpose.copying, .deleting] {
                let entry = try space.note(purpose, id: UUID(), folder: "precious", item: "x")
                #expect(space.journal.unfinished().found.isEmpty)
                let work = Journal.Unfinished(entry: entry, folder: space.path("precious"))
                #expect(throws: OperationError.self) { try space.operations().discardUnfinishedCopy(work) }
                #expect(throws: OperationError.self) { try space.operations().putBack(work) }
            }
            #expect(space.read("precious/a.txt") == "precious")
        }

        // MARK: From the adversarial review

        @Test func aFileSavedDuringTheFinalCheckIsNotTrashed() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            try source.write("folder/a.txt", "one")
            let late = source.path("folder/late.txt")
            let operations = source.operations(at: .beforeTrashingSource) {
                FileManager.default.createFile(atPath: late, contents: Data("new work".utf8))
            }
            guard case .copied = try move(source.item("folder"), to: target.root, operations)
            else { throw Failure("trashed a file that was never copied") }
            #expect(source.read("folder/late.txt") == "new work")
        }

        /// macOS puts a new date on the "downloaded from the internet" mark of every copy.
        @Test func downloadedFilesCanBeMoved() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let path = try source.write("folder/save.zks", "one")
            let mark = Array("0081;5f5e1000;Safari;1EBB0602-9412-4A9E-8B7F-70A41177132F".utf8)
            #expect(setxattr(path, "com.apple.quarantine", mark, mark.count, 0, 0) == 0)
            chmod(path, 0o444)
            let outcome = try move(source.item("folder"), to: target.root, source.operations())
            source.clean(outcome)
            guard case .moved = outcome else { throw Failure("\(outcome)") }
            var value = [UInt8](repeating: 0, count: 200)
            let length = getxattr(target.path("folder/save.zks"), "com.apple.quarantine", &value, 200, 0, 0)
            #expect(Array(value.prefix(max(0, length))) == mark)
        }

        /// Real files collect marks that made-up ones don't. Copy some to GGEZDest and pass that folder.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["GGEZ_SAMPLE"] != nil))
        func aSampleOfRealFilesCanBeMoved() throws {
            let sample = try #require(ProcessInfo.processInfo.environment["GGEZ_SAMPLE"])
            let source = try Workspace(), drive = try TemporaryDrive(megabytes: 2500)
            rename(sample, source.path("sample"))
            let mount = try drive.connect(as: "mount")
            let operations = FileOperations(
                policy: SafetyPolicy(confinement: ["/Volumes/GGEZDest", mount]), journal: source.journal, hook: nil
            )
            let plan = try operations.planMove(of: [source.item("sample")], to: mount)
            let outcome = try #require(operations.move(plan).first?.outcome)
            source.clean(outcome)
            guard case .moved = outcome else { throw Failure("\(outcome)") }
        }

        @Test func bothLinksToAFileCanBeMoved() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            try source.write("a.txt", "one")
            link(source.path("a.txt"), source.path("b.txt"))
            let operations = source.operations()
            let results = try operations.move(operations.planMove(
                of: [source.item("a.txt"), source.item("b.txt")], to: target.root
            ))
            results.forEach { source.clean($0.outcome) }
            #expect(results.count { $0.isGone } == 2)
            #expect(target.names() == ["a.txt", "b.txt"])
        }

        @Test func aFileAddedBesideTheCopyIsNotDeleted() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let path = try source.write("folder/a.txt", "one"), root = target.root
            let operations = source.operations(at: .copied) {
                Workspace.overwrite(path, "two") // Makes the move fail, so the copy is cleaned up.
                for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
                    let extra = root + "/" + name + "/folder/extra.txt"
                    FileManager.default.createFile(atPath: extra, contents: Data("precious".utf8))
                }
            }
            #expect(throws: Never.self) { _ = try move(source.item("folder"), to: target.root, operations) }
            #expect(source.read("folder/a.txt") == "two")
            let left = target.names()
            #expect(left.count == 1)
            #expect(target.names((left.first ?? "") + "/folder") == ["extra.txt"])
            #expect(source.journal.unfinished().found.count == 1)
        }

        @Test func aCopyDamagedAfterCheckingIsNotTrusted() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            try source.write("a.txt", "one")
            let root = target.root
            let operations = source.operations(at: .copied) {
                for name in (try? FileManager.default.contentsOfDirectory(atPath: root)) ?? [] {
                    Workspace.overwrite(root + "/" + name + "/a.txt", "two")
                }
            }
            guard case .failed(.copyMismatch) = try move(source.item("a.txt"), to: root, operations)
            else { throw Failure("trusted a damaged copy") }
            #expect(source.read("a.txt") == "one")
        }

        @Test func aCopyThatDisappearsKeepsTheOriginal() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            try source.write("a.txt", "one")
            let copy = target.path("a.txt")
            for replaced in [false, true] {
                let operations = source.operations(at: .beforeTrashingSource) {
                    unlink(copy)
                    if replaced { FileManager.default.createFile(atPath: copy, contents: Data("???".utf8)) }
                }
                guard case .copied = try move(source.item("a.txt"), to: target.root, operations)
                else { throw Failure("trashed the only copy") }
                #expect(source.read("a.txt") == "one")
                unlink(copy)
            }
        }

        @Test func cancellingAtTheVeryEndKeepsTheOriginal() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            try source.write("a.txt", "one")
            let box = OperationsBox()
            let operations = source.operations(at: .beforeTrashingSource) { box.operations?.cancel() }
            box.operations = operations
            guard case .copied = try move(source.item("a.txt"), to: target.root, operations)
            else { throw Failure("ignored cancel") }
            #expect(source.exists("a.txt"))
            #expect(target.read("a.txt") == "one")
        }

        @Test func aRecentFileOnAnOldFormatKeepsTheOriginal() throws {
            // HFS+ only stores whole seconds, so an edit right now couldn't be noticed.
            let source = try Workspace(on: "GGEZHfs"), target = try Workspace(on: "GGEZTiny")
            let path = try source.write("a.txt", "one")
            let operations = source.operations(at: .copied) { Workspace.overwrite(path, "two") }
            let outcome = try move(source.item("a.txt"), to: target.root, operations)
            #expect(outcome == .failed(.changed))
            #expect(source.read("a.txt") == "two")
        }

        @Test func attributesOnLinksAndPermissionsArrive() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            try source.write("folder/tool.sh", "x")
            chmod(source.path("folder/tool.sh"), 0o751)
            symlink("tool.sh", source.path("folder/link"))
            var note = Array("n".utf8)
            setxattr(source.path("folder/link"), "com.example.note", &note, 1, 0, XATTR_NOFOLLOW)
            let outcome = try move(source.item("folder"), to: target.root, source.operations())
            source.clean(outcome)
            guard case .moved = outcome else { throw Failure("\(outcome)") }
            var value: [UInt8] = [0, 0]
            #expect(getxattr(target.path("folder/link"), "com.example.note", &value, 2, 0, XATTR_NOFOLLOW) == 1)
            var info = stat()
            stat(target.path("folder/tool.sh"), &info)
            #expect(info.st_mode & 0o777 == 0o751)
        }

        @Test func resourceForksCountTowardsTheRoomNeeded() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            try source.write("a", "")
            try Data(repeating: 9, count: 40 << 20).write(to: URL(filePath: source.path("a/..namedfork/rsrc")))
            #expect(throws: OperationError.self) {
                try source.operations().planMove(of: [source.item("a")], to: target.root)
            }
        }

        @Test func ejectingTheDestinationKeepsTheOriginal() throws {
            let source = try Workspace(), drive = try TemporaryDrive()
            try source.write("folder/a.txt", "one")
            for stage in [FileOperations.Stage.copied, .published, .beforeTrashingSource] {
                let mount = try drive.connect(as: "mount")
                let policy = SafetyPolicy(confinement: ["/Volumes/GGEZDest", mount])
                let box = DriveBox(drive)
                let operations = FileOperations(policy: policy, journal: source.journal, hook: { current, _ in
                    if current == stage { box.eject() }
                })
                let plan = try operations.planMove(of: [source.item("folder")], to: mount)
                #expect(!operations.move(plan)[0].isGone, "\(stage)")
                #expect(source.read("folder/a.txt") == "one")
            }
        }
    }
}

/// Hands a drive to a hook that runs on the same thread.
private final class DriveBox: @unchecked Sendable {
    private let drive: TemporaryDrive
    init(_ drive: TemporaryDrive) {
        self.drive = drive
    }

    func eject() {
        try? drive.eject()
    }
}

extension Workspace {
    /// Changes a file's contents in place, like a program that has it open.
    static func overwrite(_ path: String, _ text: String) {
        let handle = FileHandle(forWritingAtPath: path)
        handle?.write(Data(text.utf8))
        try? handle?.close()
    }
}
