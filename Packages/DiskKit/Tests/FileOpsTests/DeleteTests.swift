import Darwin
import DiskKit
@testable import FileOps
import Foundation
import Testing

@Suite(.enabled(if: TestDrives.areMounted, "run scripts/make-fixture.sh up first"), .serialized)
struct OperationTests {}

extension OperationTests {
    struct TrashTests {
        @Test func putsItemsInTheTrash() throws {
            let space = try Workspace()
            try space.write("folder/a.txt", "content")
            let results = try space.operations().trash([space.item("folder")])
            space.clean(results[0].outcome)
            guard case let .trashed(path) = results[0].outcome else { throw Failure("\(results)") }
            #expect(!space.exists("folder"))
            #expect(path.hasPrefix("/Volumes/GGEZDest/.Trashes/"))
            #expect(try String(contentsOfFile: path + "/a.txt", encoding: .utf8) == "content")
        }

        @Test func refusesAnItemReplacedSinceTheScan() throws {
            let space = try Workspace()
            try space.write("a.txt", "old")
            let item = try space.item("a.txt")
            try FileManager.default.removeItem(atPath: space.path("a.txt"))
            try space.write("keeper", "x") // Avoids the file ID being reused.
            try space.write("a.txt", "new")
            #expect(space.operations().trash([item]).error == .changed)
            #expect(space.read("a.txt") == "new")
        }

        @Test func putsBackAnItemSwappedInAtTheLastMoment() throws {
            let space = try Workspace()
            let path = try space.write("a.txt", "chosen")
            try space.write("other.txt", "precious")
            let other = space.path("other.txt"), aside = space.path("chosen.txt")
            let operations = space.operations(at: .checked) {
                rename(path, aside)
                rename(other, path)
            }
            #expect(try operations.trash([space.item("a.txt")]).error == .changed)
            #expect(space.read("a.txt") == "precious")
            #expect(space.read("chosen.txt") == "chosen")
        }

        @Test func doesNotFollowAParentSwappedForALink() throws {
            let space = try Workspace()
            try space.write("real/a.txt", "x")
            try space.write("elsewhere/a.txt", "precious")
            let item = try space.item("real/a.txt")
            rename(space.path("real"), space.path("moved"))
            symlink(space.path("elsewhere"), space.path("real"))
            #expect(space.operations().trash([item]).error == .changed)
            #expect(space.read("elsewhere/a.txt") == "precious")
        }

        @Test func aParentSwappedForALinkAfterCheckingIsNotFollowed() throws {
            let space = try Workspace()
            try space.write("real/a.txt", "mine")
            try space.write("elsewhere/a.txt", "precious")
            let real = space.path("real"), moved = space.path("moved"), elsewhere = space.path("elsewhere")
            let operations = space.operations(at: .checked) {
                rename(real, moved)
                symlink(elsewhere, real)
            }
            #expect(try operations.trash([space.item("real/a.txt")]).error == .changed)
            #expect(space.read("elsewhere/a.txt") == "precious")
            #expect(space.read("moved/a.txt") == "mine")
        }

        @Test func refusesLockedFilesAndMissingOnes() throws {
            let space = try Workspace()
            let path = try space.write("a.txt")
            let item = try space.item("a.txt")
            chflags(path, UInt32(UF_IMMUTABLE))
            #expect(space.operations().trash([item]).error == .locked)
            chflags(path, 0)
            unlink(path)
            #expect(space.operations().trash([item]).error == .missing)
        }

        @Test func trashesALinkNotItsTarget() throws {
            let space = try Workspace()
            try space.write("target/a.txt", "precious")
            symlink(space.path("target"), space.path("link"))
            let results = try space.operations().trash([space.item("link")])
            space.clean(results[0].outcome)
            #expect(results[0].isGone)
            #expect(space.read("target/a.txt") == "precious")
        }
    }

    struct DeleteTests {
        @Test func deletesEverythingAndLeavesNothingBehind() throws {
            let space = try Workspace()
            for index in 0 ..< 50 {
                try space.write("folder/sub \(index % 5)/file \(index)", "x")
            }
            try space.write("target.txt", "precious")
            symlink(space.path("target.txt"), space.path("folder/link"))
            let operations = space.operations()
            let plan = try operations.planDeletion(of: [space.item("folder")])
            #expect(plan.itemCount == 57)
            #expect(operations.deletePermanently(plan).map(\.outcome) == [.deleted])
            #expect(space.names() == ["target.txt"])
            #expect(space.read("target.txt") == "precious")
            #expect(space.journal.unfinished().found.isEmpty)
        }

        @Test func filesAddedAfterConfirmingAreKept() throws {
            let space = try Workspace()
            try space.write("folder/old.txt", "old")
            let operations = space.operations()
            let plan = try operations.planDeletion(of: [space.item("folder")])
            try space.write("folder/new.txt", "new")
            #expect(operations.deletePermanently(plan).error == .changed)
            #expect(space.names("folder") == ["new.txt", "old.txt"])
            #expect(space.names() == ["folder"])
        }

        @Test func filesEditedAfterConfirmingAreKept() throws {
            let space = try Workspace()
            try space.write("folder/a.txt", "one")
            let operations = space.operations()
            let plan = try operations.planDeletion(of: [space.item("folder")])
            let handle = try FileHandle(forWritingTo: URL(filePath: space.path("folder/a.txt")))
            try handle.write(contentsOf: Data("two".utf8)) // Same file, same size.
            try handle.close()
            #expect(operations.deletePermanently(plan).error == .changed)
            #expect(space.read("folder/a.txt") == "two")
        }

        @Test func aFileAppearingWhileDeletingSurvives() throws {
            let space = try Workspace()
            try space.write("folder/a.txt", "x")
            // A program that already had the folder open adds a file after the last check.
            let open = Darwin.open(space.path("folder"), O_RDONLY)
            defer { close(open) }
            let operations = space.operations(at: .verifiedAside) {
                let file = openat(open, "late.txt", O_CREAT | O_WRONLY, 0o600)
                Darwin.write(file, "late", 4)
                close(file)
            }
            let plan = try operations.planDeletion(of: [space.item("folder")])
            guard case .partlyDeleted = operations.deletePermanently(plan).error else { throw Failure("deleted") }
            #expect(space.names() == ["folder"])
            #expect(space.read("folder/late.txt") == "late")
            #expect(space.journal.unfinished().found.isEmpty)
        }

        @Test func anItemSwappedInBeforeDeletingIsPutBack() throws {
            let space = try Workspace()
            let path = try space.write("folder/a.txt", "x"), folder = space.path("folder")
            _ = path
            try space.write("other/precious.txt", "precious")
            let other = space.path("other"), aside = space.path("chosen")
            let operations = space.operations(at: .checked) {
                rename(folder, aside)
                rename(other, folder)
            }
            let plan = try operations.planDeletion(of: [space.item("folder")])
            #expect(operations.deletePermanently(plan).error == .changed)
            #expect(space.read("folder/precious.txt") == "precious")
            #expect(space.read("chosen/a.txt") == "x")
            #expect(space.names() == ["chosen", "folder"])
        }

        @Test func whenTheOldNameIsTakenTheItemStaysRecoverable() throws {
            let space = try Workspace()
            try space.write("a.txt", "mine")
            let path = space.path("a.txt")
            let operations = space.operations(at: .setAside) {
                // Something new takes the name, and the set-aside file is edited too.
                FileManager.default.createFile(atPath: path, contents: Data("newcomer".utf8))
                let staging = (path as NSString).deletingLastPathComponent
                for name in (try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? []
                    where name.hasPrefix(".ggez-staging-")
                {
                    let handle = FileHandle(forWritingAtPath: staging + "/" + name + "/a.txt")
                    handle?.write(Data("edit".utf8))
                    try? handle?.close()
                }
            }
            let plan = try operations.planDeletion(of: [space.item("a.txt")])
            guard case .leftAside = operations.deletePermanently(plan).error else { throw Failure("not left aside") }
            #expect(space.read("a.txt") == "newcomer")

            // The next launch offers to put it back, without replacing the newcomer.
            let unfinished = space.journal.unfinished().found
            #expect(unfinished.count == 1)
            try space.operations().putBack(unfinished[0])
            #expect(space.names() == ["a 2.txt", "a.txt"])
            #expect(space.read("a 2.txt") == "edit")
            #expect(space.journal.unfinished().found.isEmpty)
        }

        @Test func refusesUnreadableAndLockedContents() throws {
            let space = try Workspace()
            try space.write("folder/private/a.txt")
            chmod(space.path("folder/private"), 0)
            #expect(try space.operations().planDeletion(of: [space.item("folder")]).problems.error == .unreadable)
            chmod(space.path("folder/private"), 0o700)
            chflags(space.path("folder/private/a.txt"), UInt32(UF_IMMUTABLE))
            #expect(try space.operations().planDeletion(of: [space.item("folder")]).problems.error == .locked)
            chflags(space.path("folder/private/a.txt"), 0)
        }

        @Test func cancellingPutsEverythingBack() throws {
            let space = try Workspace()
            try space.write("folder/a.txt")
            let box = OperationsBox()
            let operations = space.operations(at: .setAside) { box.operations?.cancel() }
            box.operations = operations
            let plan = try operations.planDeletion(of: [space.item("folder")])
            #expect(operations.deletePermanently(plan).error == .cancelled)
            #expect(space.names() == ["folder"])
            #expect(space.exists("folder/a.txt"))
        }

        @Test func veryDeepFoldersWork() async throws {
            let space = try Workspace()
            var descriptor = open(space.root, O_RDONLY)
            for _ in 0 ..< 400 {
                mkdirat(descriptor, "deep folder name", 0o700)
                let next = openat(descriptor, "deep folder name", O_RDONLY)
                close(descriptor)
                descriptor = next
            }
            close(descriptor)
            let item = try space.item("deep folder name"), operations = space.operations()
            let outcomes = await FileOperations.onWorkerThread {
                operations.deletePermanently(operations.planDeletion(of: [item])).map(\.outcome)
            }
            #expect(outcomes == [.deleted])
            #expect(space.names().isEmpty)
        }

        // MARK: From the adversarial review

        @Test func cancellingStopsPartWayAndKeepsTheRest() throws {
            let space = try Workspace()
            for index in 0 ..< 50 {
                try space.write("folder/\(index % 5)/file \(index)")
            }
            let box = OperationsBox()
            let operations = space.operations(at: .deletedOne) { box.operations?.cancel() }
            box.operations = operations
            let plan = try operations.planDeletion(of: [space.item("folder")])
            // 50 files and 6 folders, minus the one that was already deleted.
            #expect(operations.deletePermanently(plan).error == .partlyDeleted(remaining: 55))
            let left = FileManager.default.enumerator(atPath: space.path("folder"))?.allObjects.count
            #expect(left == 54)
            #expect(space.names() == ["folder"])
        }

        @Test func bothLinksToAFileCanBeDeleted() throws {
            let space = try Workspace()
            try space.write("one/a.bin")
            try space.write("two/other")
            link(space.path("one/a.bin"), space.path("two/b.bin"))
            link(space.path("one/a.bin"), space.path("c.bin"))
            let operations = space.operations()
            let plan = try operations.planDeletion(of: [
                space.item("one/a.bin"), space.item("c.bin"), space.item("two"),
            ])
            #expect(operations.deletePermanently(plan).map(\.outcome) == [.deleted, .deleted, .deleted])
            #expect(space.names() == ["one"])
        }

        @Test func openAppsAreLeftAlone() throws {
            let space = try Workspace()
            try space.write("Apps/Editor.app/Contents/MacOS/Editor")
            try space.write("Apps/Closed.app/Contents/MacOS/Closed")
            let app = space.path("Apps/Editor.app")
            let operations = FileOperations(
                policy: TestDrives.policy, journal: space.journal, runningApps: { [app] }, hook: nil
            )
            for name in ["Apps", "Apps/Editor.app", "Apps/Editor.app/Contents"] {
                let item = try space.item(name)
                #expect(operations.planDeletion(of: [item]).problems.error == .appRunning("Editor"), "\(name)")
                #expect(operations.trash([item]).error == .appRunning("Editor"), "\(name)")
            }
            let closed = try operations.planDeletion(of: [space.item("Apps/Closed.app")])
            #expect(closed.items.count == 1)
        }

        @Test func aFileSwappedInWhileDeletingSurvives() throws {
            let space = try Workspace()
            try space.write("folder/a.txt", "x")
            try space.write("precious.txt", "y") // Same size.
            let open = Darwin.open(space.path("folder"), O_RDONLY), precious = space.path("precious.txt")
            defer { close(open) }
            let operations = space.operations(at: .verifiedAside) {
                renameat(open, "a.txt", open, "renamed.txt")
                renameat(AT_FDCWD, precious, open, "a.txt")
            }
            let plan = try operations.planDeletion(of: [space.item("folder")])
            guard case .partlyDeleted = operations.deletePermanently(plan).error else { throw Failure("deleted") }
            #expect(space.read("folder/a.txt") == "y")
            #expect(space.read("folder/renamed.txt") == "x")
        }

        @Test func anEditWithItsDateRestoredIsNoticed() throws {
            let space = try Workspace()
            let path = try space.write("a.txt", "one")
            let operations = space.operations()
            let plan = try operations.planDeletion(of: [space.item("a.txt")])
            var info = stat()
            stat(path, &info)
            Workspace.overwrite(path, "two")
            var times = [info.st_atimespec, info.st_mtimespec]
            utimensat(AT_FDCWD, path, &times, 0)
            #expect(operations.deletePermanently(plan).error == .changed)
            #expect(space.read("a.txt") == "two")
        }

        @Test func overlappingSelectionsAreHandledOnce() throws {
            let space = try Workspace()
            try space.write("folder/a.txt")
            let operations = space.operations()
            let plan = try operations.planDeletion(of: [
                space.item("folder/a.txt"), space.item("folder"), space.item("folder"),
            ])
            #expect(plan.itemCount == 2)
            #expect(operations.deletePermanently(plan).map(\.outcome) == [.deleted])
        }

        @Test func anInterruptedDeleteSurvivesReconnectingElsewhere() throws {
            let drive = try TemporaryDrive()
            let space = try Workspace(), id = UUID()
            var mount = try drive.connect(as: "first")
            let name = Journal.Entry.folderName(.deleting, id)
            // As if the app stopped right after moving "report" aside, with one file mid-deletion.
            let bin = mount + "/work/" + name + "/" + UUID().uuidString
            try FileManager.default.createDirectory(atPath: bin, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: mount + "/work/" + name + "/report", contents: Data("mine".utf8))
            FileManager.default.createFile(atPath: bin + "/item", contents: Data("half".utf8))
            try space.journal.add(Journal.Entry(
                purpose: .deleting, id: id, folder: Descriptor.folder(mount + "/work/" + name), itemName: "report"
            ))
            #expect(space.journal.unfinished().found.count == 1)

            try drive.eject()
            #expect(space.journal.unfinished().found.isEmpty)
            #expect(space.journal.unfinished().waiting.map(\.driveName) == ["GGEZTemporary"])

            mount = try drive.connect(as: "second place")
            let found = space.journal.unfinished().found
            #expect(found.count == 1)
            let operations = FileOperations(policy: SafetyPolicy(confinement: [mount]), journal: space.journal)
            try operations.putBack(found[0])
            #expect(try String(contentsOfFile: mount + "/work/report", encoding: .utf8) == "mine")
            #expect(try String(contentsOfFile: mount + "/work/report (recovered)/item", encoding: .utf8) == "half")
            #expect(space.journal.unfinished().waiting.isEmpty)
        }

        /// The number shown to the user, compared with what the drive really gives back.
        @Test func freedSpaceIsWithinThePrediction() throws {
            let space = try Workspace()
            _ = try space.random("plain.bin", megabytes: 12)
            _ = try space.random("clones/a.bin", megabytes: 20)
            clonefile(space.path("clones/a.bin"), space.path("clones/b.bin"), 0)
            clonefile(space.path("clones/a.bin"), space.path("outside.bin"), 0)
            let handle = try FileHandle(forWritingTo: URL(filePath: space.path("outside.bin")))
            try handle.write(contentsOf: Data(count: 2 << 20))
            try handle.close()
            _ = try space.random("linked/a.bin", megabytes: 8)
            link(space.path("linked/a.bin"), space.path("linked elsewhere.bin"))
            sync()

            for name in ["clones", "linked", "plain.bin"] {
                let tree = try DiskScanner(path: space.root).runBlocking().tree
                let node = try #require(tree.node(at: space.path(name)))
                let estimate = tree.estimateFreed(removing: [node])
                let before = try #require(Volume.availableSpace(at: space.root))
                let operations = space.operations()
                let plan = operations.planDeletion(of: [FileItem(tree: tree, node: node)])
                #expect(operations.deletePermanently(plan).map(\.outcome) == [.deleted])
                sync()
                usleep(300_000)
                let freed = try #require(Volume.availableSpace(at: space.root)) - before
                let slack = estimate.atMost / 100 + 8_000_000
                #expect(freed >= estimate.atLeast - slack, "\(name): freed \(freed), promised \(estimate.atLeast)")
                #expect(freed <= estimate.atMost + slack, "\(name): freed \(freed), at most \(estimate.atMost)")
                if name == "clones" { #expect(estimate.atLeast < 1_000_000) }
                if name == "linked" { #expect(estimate.atMost == 0) }
                if name == "plain.bin" { #expect(estimate.atLeast >= 12 << 20) }
            }
        }
    }
}

struct Failure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) {
        self.description = description
    }
}

final class OperationsBox: @unchecked Sendable {
    var operations: FileOperations?
}
