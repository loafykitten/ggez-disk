import Darwin
import DiskKit
@testable import FileOps
import Foundation
import Testing

extension OperationTests {
    struct MoveTests {
        private func move(
            _ item: FileItem, to destination: String, _ operations: FileOperations,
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
                    space.item("folder"), to: space.path(destination), space.operations(),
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
            #expect(source.journal.unfinished().isEmpty)
        }

        @Test func linksCannotGoToExFAT() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZExfat")
            try source.write("folder/a.txt")
            symlink("a.txt", source.path("folder/link"))
            guard case .failed(.unsupported) = try move(
                source.item("folder"), to: target.root, source.operations(),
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
            #expect(source.journal.unfinished().isEmpty)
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
            let operations = source.operations(at: .beforeTrashingSource) { Workspace.overwrite(path, "two") }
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
            #expect(source.journal.unfinished().isEmpty)
        }

        @Test func anInterruptedCopyCanBeDiscarded() throws {
            let source = try Workspace(), target = try Workspace(on: "GGEZTiny")
            let id = UUID(), folder = ".ggez-partial-" + id.uuidString
            try target.write(folder + "/half/a.txt", "half")
            chmod(target.path(folder + "/half"), 0o500)
            let item = try target.item(folder)
            let entry = Journal.Entry(
                id: id, purpose: .copying, folder: target.path(folder), folderID: item.fileID,
                fileSystem: item.fileSystem, original: source.path("half"), date: .now,
            )
            try source.journal.add(entry)
            #expect(source.journal.unfinished() == [entry])
            try source.operations().discardUnfinishedCopy(entry)
            #expect(target.names().isEmpty)
            #expect(source.journal.unfinished().isEmpty)
        }

        @Test func aForgedJournalNoteIsIgnored() throws {
            let space = try Workspace()
            try space.write("precious/a.txt", "precious")
            let item = try space.item("precious")
            for purpose in [Journal.Entry.Purpose.copying, .deleting] {
                let entry = Journal.Entry(
                    id: UUID(), purpose: purpose, folder: space.path("precious"), folderID: item.fileID,
                    fileSystem: item.fileSystem, original: space.path("x"), date: .now,
                )
                try space.journal.add(entry)
                #expect(throws: OperationError.self) { try space.operations().discardUnfinishedCopy(entry) }
                #expect(throws: OperationError.self) { try space.operations().putBack(entry) }
            }
            #expect(space.journal.unfinished().isEmpty)
            #expect(space.read("precious/a.txt") == "precious")
        }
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
