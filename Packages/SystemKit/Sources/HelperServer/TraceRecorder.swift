import Darwin
import Foundation
import HelperKit
import ProcessKit
import Synchronization

/// Follows which process writes which file, until stopped or for two hours at most.
final class TraceRecorder: Sendable {
    static let longestSeconds = 2 * 60 * 60
    private let process: Process
    private let tally = Mutex(WriteTally())
    private let reader = DispatchGroup()

    init(program: String = "/usr/bin/fs_usage", arguments: [String]? = nil) throws {
        let process = Process()
        process.executableURL = URL(filePath: program)
        // Wide, so names aren't cut to the size of a window that doesn't exist. fs_usage also ends by
        // itself, in case this process is killed.
        process.arguments = arguments
            ?? ["-w", "-t", String(Self.longestSeconds), "-f", "pathname", "-f", "diskio"]
        process.environment = ["PATH": "/usr/bin:/bin", "LC_ALL": "C"]
        process.currentDirectoryURL = URL(filePath: "/")
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let output = Pipe()
        process.standardOutput = output
        self.process = process
        do {
            try process.run()
        } catch {
            throw HelperError("Recording couldn't start. \(error.localizedDescription)")
        }
        let descriptor = output.fileHandleForReading.fileDescriptor
        DispatchQueue.global(qos: .userInitiated).async(group: reader) { [self] in
            withExtendedLifetime(output) { read(descriptor) }
        }
    }

    private func read(_ descriptor: Int32) {
        var rest: [UInt8] = []
        rest.reserveCapacity(1 << 18)
        var buffer = [UInt8](repeating: 0, count: 1 << 18)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            rest.append(contentsOf: buffer[..<count])
            guard let end = rest.lastIndex(of: 10) else { continue }
            tally.withLock { tally in
                rest.withUnsafeBufferPointer { raw in
                    var lineStart = 0
                    var index = 0
                    while index < end {
                        if raw[index] == 10 {
                            if index > lineStart {
                                tally.add(UnsafeBufferPointer(rebasing: raw[lineStart ..< index]))
                            }
                            lineStart = index + 1
                        }
                        index += 1
                    }
                    if end > lineStart {
                        tally.add(UnsafeBufferPointer(rebasing: raw[lineStart ..< end]))
                    }
                }
            }
            let remaining = rest.count - (end + 1)
            if remaining == 0 {
                rest.removeAll(keepingCapacity: true)
            } else {
                rest.removeSubrange(...end)
            }
        }
    }

    func stop() -> WriteTrace {
        if process.isRunning { process.terminate() }
        // It prints what it still holds before it goes. If it hangs, it doesn't get to hold us up.
        if reader.wait(timeout: .now() + 5) == .timedOut {
            kill(process.processIdentifier, SIGKILL)
            _ = reader.wait(timeout: .now() + 2)
        }
        process.waitUntilExit()
        return tally.withLock(\.trace)
    }
}
