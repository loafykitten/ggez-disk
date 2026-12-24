@testable import FileOps
import Foundation
import Testing

struct LogTests {
    @Test func appendsOneLinePerItem() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ggez-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "sub/Operations.log"), log = OperationLog(file: file)
        let item = FileItem(path: "/Volumes/X/new\nline", fileSystem: .init(), fileID: 1, kind: .file)
        log.append([OperationResult(item: item, outcome: .deleted)])
        log.append([
            OperationResult(item: item, outcome: .failed(.locked)),
            OperationResult(item: item, outcome: .trashed(at: "/t")),
        ])
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        #expect(lines.count == 3)
        #expect(lines[0].hasSuffix("DELETED  /Volumes/X/new\\nline"))
        #expect(lines[2].contains("TRASHED"))
    }
}
