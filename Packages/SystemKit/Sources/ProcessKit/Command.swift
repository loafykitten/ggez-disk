import Darwin
import Foundation

/// Runs one of macOS's own tools and collects what it prints.
public enum Command {
    public struct Output: Sendable {
        public var status: Int32
        public var data: Data
        public var errors: String
        public var didTimeOut: Bool

        public var text: String {
            String(decoding: data, as: UTF8.self)
        }

        public var isSuccess: Bool {
            status == 0 && !didTimeOut
        }
    }

    /// Blocks until the tool is done. The program is always a full path, and arguments never pass
    /// through a shell. Needs no other thread, so any number can run at the same time.
    public static func runBlocking(
        _ program: String, _ arguments: [String], timeout: TimeInterval = 20, maximumBytes: Int = 64 << 20
    ) -> Output {
        precondition(program.hasPrefix("/"))
        let process = Process()
        process.executableURL = URL(filePath: program)
        process.arguments = arguments
        // Fixed, so the output doesn't depend on the user's language or shell setup.
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C", "LANG": "C"]
        process.currentDirectoryURL = URL(filePath: "/")
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do {
            try process.run()
        } catch {
            return Output(status: -1, data: Data(), errors: error.localizedDescription, didTimeOut: false)
        }

        // Both pipes are emptied as they fill, or a full one would stall the tool.
        var streams = [
            Stream(descriptor: output.fileHandleForReading.fileDescriptor, limit: maximumBytes),
            Stream(descriptor: errors.fileHandleForReading.fileDescriptor, limit: 1 << 20),
        ]
        let deadline = ContinuousClock.now + .seconds(timeout)
        var didTimeOut = false
        while streams.contains(where: { !$0.isDone }) {
            let left = deadline - .now
            if left <= .zero {
                // Still ours to end: it hasn't been waited for, so its ID can't belong to anyone else.
                didTimeOut = true
                kill(process.processIdentifier, SIGKILL)
                break
            }
            var polls = streams.map { pollfd(fd: $0.isDone ? -1 : $0.descriptor, events: Int16(POLLIN), revents: 0) }
            let wait = Int32(clamping: left.components.seconds * 1000 + left.components
                .attoseconds / 1_000_000_000_000_000 + 1)
            guard poll(&polls, nfds_t(polls.count), wait) >= 0 || errno == EINTR else { break }
            for index in streams.indices where polls[index].revents != 0 {
                streams[index].read()
            }
        }
        // A tool can close its output and still not end.
        while !didTimeOut, process.isRunning {
            if ContinuousClock.now >= deadline {
                didTimeOut = true
                kill(process.processIdentifier, SIGKILL)
            } else {
                usleep(1000)
            }
        }
        process.waitUntilExit()
        return Output(
            status: process.terminationStatus, data: streams[0].data,
            errors: String(decoding: streams[1].data, as: UTF8.self), didTimeOut: didTimeOut
        )
    }

    /// The same, without holding up the caller's thread.
    public static func run(_ program: String, _ arguments: [String], timeout: TimeInterval = 20) async -> Output {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runBlocking(program, arguments, timeout: timeout))
            }
        }
    }

    private struct Stream {
        let descriptor: Int32
        let limit: Int
        var data = Data()
        var isDone = false

        mutating func read() {
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { return }
            guard count > 0 else {
                isDone = true
                return
            }
            // Keep reading past the limit, so the tool can finish.
            if data.count < limit { data.append(contentsOf: buffer[..<count]) }
        }
    }
}
