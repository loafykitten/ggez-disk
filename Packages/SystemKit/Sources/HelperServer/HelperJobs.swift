import Darwin
import Foundation
import HelperKit
import ProcessKit

/// What the helper does as root. Everything here gets checked input, runs one fixed thing, and
/// hands back what it found.
public struct HelperJobs: Sendable {
    private let daemonFolder: String

    public init(daemonFolder: String = "/Library/LaunchDaemons") {
        self.daemonFolder = daemonFolder
    }

    func run(_ job: HelperJob, encoder: JSONEncoder) throws -> Data {
        switch job {
        case .version: return try encoder.encode(Helper.version)
        case .usage: return try encoder.encode(Usage.all())
        case let .openFiles(mount):
            guard Self.isMountPoint(mount) else { throw HelperError("That isn't a connected drive.") }
            return try encoder.encode(OpenFiles.on(mount))
        case .deletedFiles: return try encoder.encode(OpenFiles.deleted())
        case .listeners: return try encoder.encode(Ports.listening())
        case .backgroundItems:
            return try encoder.encode(output("/usr/bin/sfltool", ["dumpbtm"], timeout: 30))
        case let .setDaemon(label, isOn):
            try setDaemon(label, isOn: isOn)
            return try encoder.encode(true)
        case .power:
            return try encoder.encode(output(
                "/usr/bin/powermetrics", ["-n", "1", "-i", "1000", "-f", "plist", "-s", "cpu_power,gpu_power,thermal"],
                timeout: 15
            ))
        case let .measure(paths):
            return try encoder.encode(paths.prefix(5000).map { FolderSize.measure($0) })
        case let .deleteSnapshot(date):
            guard Self.isSnapshotDate(date) else { throw HelperError("That isn't a snapshot's date.") }
            _ = try output("/usr/bin/tmutil", ["deletelocalsnapshots", date], timeout: 120)
            return try encoder.encode(true)
        case .startRecording, .stopRecording: throw HelperError("Recordings belong to a connection.")
        }
    }

    private func output(_ program: String, _ arguments: [String], timeout: TimeInterval) throws -> Data {
        let result = Command.runBlocking(program, arguments, timeout: timeout)
        if result.didTimeOut { throw HelperError("macOS took too long to answer.") }
        guard result.isSuccess else {
            throw HelperError(result.errors.isEmpty ? "macOS couldn't do that." : String(result.errors.prefix(400)))
        }
        return result.data
    }

    // MARK: Startup items

    /// Turns a startup item for the whole Mac off or back on. Its file stays as it is.
    private func setDaemon(_ label: String, isOn: Bool) throws {
        let file = try daemonFile(label)
        let target = "system/" + label
        if isOn {
            _ = try output("/bin/launchctl", ["enable", target], timeout: 20)
            // Fails if it's already loaded, which is fine.
            _ = Command.runBlocking("/bin/launchctl", ["bootstrap", "system", file])
        } else {
            _ = try output("/bin/launchctl", ["disable", target], timeout: 20)
            _ = Command.runBlocking("/bin/launchctl", ["bootout", target])
        }
    }

    /// Only labels that belong to a file in the folder for such items, and never Apple's or our own.
    func daemonFile(_ label: String) throws -> String {
        guard Self.isValid(label: label) else { throw HelperError("That isn't a startup item.") }
        guard !label.lowercased().hasPrefix("com.apple."), label != Helper.label else {
            throw HelperError("This one can't be changed.")
        }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: daemonFolder)) ?? []
        for name in names.sorted() where name.hasSuffix(".plist") {
            let path = daemonFolder + "/" + name
            var info = stat()
            // A link, or a file someone else could rewrite, isn't loaded as root by us.
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size < 1 << 20,
                  geteuid() != 0 || (info.st_uid == 0 && info.st_mode & 0o022 == 0),
                  let data = FileManager.default.contents(atPath: path),
                  let list = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                  list["Label"] as? String == label
            else { continue }
            return path
        }
        throw HelperError("There is no startup item with that name.")
    }

    static func isValid(label: String) -> Bool {
        !label.isEmpty && label.utf8.count < 256 && !label.hasPrefix("-") && label.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (65 ... 90).contains(byte) || (97 ... 122).contains(byte)
                || byte == UInt8(ascii: ".") || byte == UInt8(ascii: "-") || byte == UInt8(ascii: "_")
        }
    }

    // MARK: Checks

    /// "2026-12-24-130703", the way Time Machine names its snapshots.
    static func isSnapshotDate(_ text: String) -> Bool {
        text.wholeMatch(of: /[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}/) != nil
    }

    static func isMountPoint(_ path: String) -> Bool {
        var info = statfs()
        guard path.hasPrefix("/"), statfs(path, &info) == 0 else { return false }
        return withUnsafeBytes(of: info.f_mntonname) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        } == path
    }
}
