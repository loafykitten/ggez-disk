import CBulkScan
@testable import DiskKit
import Foundation
import Testing

struct DecoderTests {
    private func withRealBatch(_ body: (UnsafeMutableRawPointer, Int, Int32) throws -> Void) throws {
        try withTemporaryFolder { folder in
            for index in 0 ..< 20 {
                try Data(count: index * 1000).write(to: folder.appending(path: "file \(index)"))
            }
            let size = 64 * 1024
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 8)
            defer { buffer.deallocate() }
            let descriptor = ggez_open_directory(folder.path)
            #expect(descriptor >= 0)
            defer { close(descriptor) }
            let count = ggez_read_batch(descriptor, buffer, size)
            #expect(count == 20)
            try body(buffer, size, count)
        }
    }

    @Test func `truncated buffers are rejected`() throws {
        try withRealBatch { buffer, _, count in
            var entries = [ggez_entry](repeating: ggez_entry(), count: Int(count))
            for size in stride(from: 0, to: 2000, by: 7) {
                // An exact-size copy, so the address sanitizer catches reads past the end.
                let copy = UnsafeMutableRawPointer.allocate(byteCount: max(1, size), alignment: 1)
                defer { copy.deallocate() }
                copy.copyMemory(from: buffer, byteCount: size)
                #expect(ggez_decode_batch(copy, size, count, &entries) == -1)
            }
        }
    }

    @Test func `damaged buffers never read out of bounds`() throws {
        try withRealBatch { buffer, _, count in
            var random = SystemRandomNumberGenerator()
            var entries = [ggez_entry](repeating: ggez_entry(), count: Int(count))
            let size = 4096
            for _ in 0 ..< 5000 {
                let copy = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1)
                defer { copy.deallocate() }
                copy.copyMemory(from: buffer, byteCount: size)
                for _ in 0 ..< 8 {
                    copy.storeBytes(
                        of: UInt8.random(in: 0 ... 255, using: &random),
                        toByteOffset: Int.random(in: 0 ..< size, using: &random),
                        as: UInt8.self
                    )
                }
                let decoded = ggez_decode_batch(copy, size, count, &entries)
                guard decoded > 0 else { continue }
                for entry in entries where entry.name != nil {
                    let offset = UnsafeRawPointer(entry.name) - UnsafeRawPointer(copy)
                    #expect(offset >= 0 && offset + Int(entry.name_length) <= size)
                }
            }
        }
    }

    @Test func `fallback agrees with bulk`() throws {
        try withTemporaryFolder { folder in
            try Data(count: 10000).write(to: folder.appending(path: "a"))
            try FileManager.default.createDirectory(at: folder.appending(path: "b"), withIntermediateDirectories: true)
            let descriptor = open(folder.path, O_RDONLY)
            defer { close(descriptor) }
            var found: [String: Int64] = [:]
            let result = withUnsafeMutablePointer(to: &found) {
                ggez_read_fallback(descriptor, { entry, context in
                    let name = String(cString: entry!.pointee.name)
                    context!.assumingMemoryBound(to: [String: Int64].self).pointee[name] = entry!.pointee.logical_size
                    return true
                }, $0)
            }
            #expect(result == 0)
            #expect(found == ["a": 10000, "b": 0])
        }
    }
}

struct ScannerTests {
    @Test func `missing folder throws`() {
        #expect(throws: ScanError.cannotOpen(path: "/nope/nothing", code: ENOENT)) {
            try DiskScanner(path: "/nope/nothing")
        }
    }

    @Test func `empty folder`() throws {
        try withTemporaryFolder { folder in
            let result = try DiskScanner(path: folder.path).runBlocking()
            #expect(result.outcome == .complete)
            #expect(result.tree.count == 1)
            #expect(result.tree.size(0) == 0)
        }
    }

    @Test func `identify distinguishes root and data volume`() {
        let rootFD = ggez_open_directory("/")
        let dataFD = ggez_open_directory(PathMapper.dataVolume)
        guard rootFD >= 0, dataFD >= 0 else {
            if rootFD >= 0 { close(rootFD) }
            if dataFD >= 0 { close(dataFD) }
            return
        }
        defer {
            close(rootFD)
            close(dataFD)
        }
        var rootID = ggez_identity()
        var dataID = ggez_identity()
        #expect(ggez_identify(rootFD, &rootID) == 0)
        #expect(ggez_identify(dataFD, &dataID) == 0)
        #expect(FileSystemID(rootID) != FileSystemID(dataID))
    }

    @Test func `swapped for A link is not followed`() throws {
        try withTemporaryFolder { folder in
            let real = folder.appending(path: "real"), link = folder.appending(path: "root/link")
            try FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: folder.appending(path: "root"),
                withIntermediateDirectories: true
            )
            try Data(count: 100_000).write(to: real.appending(path: "x"))
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
            let result = try DiskScanner(path: folder.appending(path: "root").path).runBlocking()
            #expect(result.progress.files == 1)
            #expect(result.tree.size(0) == 0)
            // A path through a link is refused even when only a middle part is the link.
            let descriptor = ggez_open_directory(folder.path + "/root/link/.")
            #expect(descriptor == -1)
        }
    }

    @Test func `survives files changing during the scan`() throws {
        try withTemporaryFolder { folder in
            for index in 0 ..< 300 {
                let sub = folder.appending(path: "d\(index)/e")
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                try Data(count: 5000).write(to: sub.appending(path: "f"))
            }
            let churn = Thread {
                for index in 0 ..< 300 {
                    try? FileManager.default.removeItem(at: folder.appending(path: "d\(299 - index)"))
                }
            }
            churn.start()
            for _ in 0 ..< 20 {
                let result = try DiskScanner(path: folder.path).runBlocking()
                #expect(result.outcome == .complete)
                #expect(result.tree.children(0).allSatisfy { !result.tree.isRemoved($0) })
            }
            while !churn.isFinished {
                usleep(1000)
            }
        }
    }

    @Test func `cancelled before starting`() throws {
        try withTemporaryFolder { folder in
            let scanner = try DiskScanner(path: folder.path)
            scanner.cancel()
            let result = scanner.runBlocking()
            #expect(result.outcome == .cancelled)
            // Never opened, so its contents are unknown rather than empty.
            #expect(result.tree.flags(0).contains(.unreadable))
        }
    }
}

struct UnreadableTests {
    @Test func beingLockedOutOfOnesOwnFolderIsReported() throws {
        try withTemporaryFolder { folder in
            let locked = folder.appending(path: "locked")
            try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
            chmod(locked.path, 0)
            defer { chmod(locked.path, 0o700) }
            let counts = try DiskScanner(path: folder.path).runBlocking().tree.unreadableCounts
            #expect(counts.all == 1 && counts.isPrivate == 0 && counts.hasFailed == 1)
        }
    }

    @Test func systemFoldersAreNotCalledFailures() throws {
        // Has a folder that belongs to root and is closed to everyone else.
        let counts = try DiskScanner(path: "/private/etc").runBlocking().tree.unreadableCounts
        #expect(counts.hasFailed == 0)
    }
}

/// What happens while macOS holds a folder back to ask the user for permission.
struct WaitingTests {
    /// Scans two folders, one of which doesn't open until `body` is done with the scanner.
    private func withHeldFolder(_ body: (DiskScanner, Thread, () -> ScanResult?) throws -> Void) throws {
        try withTemporaryFolder { folder in
            for name in ["Held", "Open"] {
                let sub = folder.appending(path: name)
                try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
                try Data(count: 5000).write(to: sub.appending(path: "file"))
            }
            let gate = DispatchSemaphore(value: 0), done = Box()
            let scanner = try DiskScanner(path: folder.path, onOpen: { path in
                if path.hasSuffix("/Held") { gate.wait() }
            })
            let thread = Thread { done.result = scanner.runBlocking() }
            thread.start()
            defer { gate.signal() }
            try body(scanner, thread) { done.result }
            gate.signal()
            usleep(200_000) // Lets the held thread run into whatever is left of the scan.
        }
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var value: ScanResult?
        var result: ScanResult? {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }

    @Test func namesTheFolderBeingHeld() throws {
        try withHeldFolder { scanner, _, result in
            usleep(400_000)
            #expect(scanner.waitingFolder(atLeast: .milliseconds(200))?.hasSuffix("/Held") == true)
            #expect(scanner.waitingFolder(atLeast: .seconds(60)) == nil)
            #expect(result() == nil)
        }
    }

    @Test func cancellingDoesNotWaitForTheAnswer() throws {
        try withHeldFolder { scanner, _, result in
            usleep(300_000)
            scanner.cancel()
            let start = ContinuousClock.now
            while result() == nil, ContinuousClock.now - start < .seconds(5) {
                usleep(10000)
            }
            let finished = try #require(result())
            #expect(ContinuousClock.now - start < .seconds(2))
            #expect(finished.outcome == .cancelled)
            #expect(finished.tree.flags(finished.tree.find("Held")).contains(.unreadable))
            #expect(finished.tree.size(finished.tree.find("Open")) > 0)
        }
    }

    @Test func nothingIsReportedOnceEverythingOpened() throws {
        try withTemporaryFolder { folder in
            let scanner = try DiskScanner(path: folder.path)
            #expect(scanner.runBlocking().outcome == .complete)
            #expect(scanner.waitingFolder(atLeast: .zero) == nil)
        }
    }
}

@Suite(.enabled(if: Manifest.current != nil, "run scripts/make-fixture.sh up first"), .serialized)
struct FixtureTests {
    private let manifest = Manifest.current!

    private func scan(workers: Int = 6) throws -> ScanResult {
        try DiskScanner(path: "/Volumes/GGEZTest", workers: workers).runBlocking()
    }

    @Test func `matches the manifest exactly`() throws {
        let result = try scan()
        let tree = result.tree
        // The system adds hidden folders of its own at the top of each volume.
        let mine = tree.children(0).filter { !tree.name($0).hasPrefix(".") }
        #expect(mine.reduce(0) { $0 + tree.size($1) } == manifest.allocated)
        for (name, size) in manifest.topFolders {
            #expect(tree.size(tree.find(name)) == size, "\(name)")
        }
        var files = 0, folders = 0, unreadable = 0, logical: Int64 = 0
        for top in mine {
            tree.forEachItem(in: top) { node in
                if tree.isDirectory(node) { folders += 1 } else { files += 1 }
                if tree.flags(node).contains(.unreadable) { unreadable += 1 }
                logical += tree.logicalSize(node)
            }
        }
        #expect(files == manifest.files)
        #expect(folders == manifest.folders)
        #expect(unreadable == manifest.unreadable)
        #expect(logical == manifest.logical)
    }

    @Test func `owners match the manifest`() throws {
        let tree = try scan().tree
        for group in manifest.sharedGroups {
            #expect(!tree.flags(tree.find(group.owner)).contains(.sharedCopy))
            for copy in group.copies {
                #expect(tree.countedCopy(of: tree.find(copy)) == tree.find(group.owner))
            }
        }
    }

    @Test func `other drives are not entered`() throws {
        let tree = try scan().tree
        let mount = tree.find("Mounted drive")
        #expect(tree.flags(mount).contains(.mountPoint))
        #expect(tree.children(mount).isEmpty)
    }

    @Test func `same answer every time`() throws {
        let sizes = try (0 ..< 20).map { run in
            let tree = try scan(workers: 1 + run % 12).tree
            return tree.children(0).map { "\(tree.name($0)) \(tree.size($0)) \(tree.itemCount($0))" }.sorted()
        }
        #expect(Set(sizes).count == 1)
    }

    @Test func `cancel stops quickly`() throws {
        let scanner = try DiskScanner(path: "/Volumes/GGEZTest")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.05) { scanner.cancel() }
        let result = scanner.runBlocking()
        #expect(result.outcome == .cancelled)
        #expect(result.duration < .seconds(1))
    }

    @Test func `rescanning A folder changes nothing`() throws {
        var tree = try scan().tree
        let before = tree.size(0)
        let folder = tree.find("Links/a")
        try tree.graft(DiskScanner(path: tree.path(folder)).runBlocking().tree, at: folder)
        #expect(tree.size(0) == before)
        #expect(tree.size(tree.find("Links")) == manifest.topFolders["Links"])
    }

    @Test func `accounting adds up to used space`() throws {
        let volume = try #require(Volume.mounted().first { $0.name == "GGEZTest" })
        #expect(volume.kind == .diskImage)
        var tree = try VolumeScan.scanner(for: volume).runBlocking().tree
        VolumeScan.account(for: volume, in: &tree)
        #expect(tree.size(0) == volume.used)
        #expect(try tree.size(#require(tree.unaccountedNode)) < 8_000_000)
    }

    @Test func `other file systems`() throws {
        for name in ["GGEZExfat", "GGEZHfs"] {
            let tree = try DiskScanner(path: "/Volumes/\(name)").runBlocking()
            #expect(tree.outcome == .complete)
        }
    }
}
