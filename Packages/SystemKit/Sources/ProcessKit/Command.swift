import Darwin
import Foundation
import Synchronization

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
    /// through a shell.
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
        let didTimeOut = Atomic<Bool>(false)
        let watchdog = DispatchSource.makeTimerSource(queue: .global())
        watchdog.schedule(deadline: .now() + timeout)
        let pid = process.processIdentifier
        let stop = StopFlag()
        watchdog.setEventHandler { stop.stop(pid) }
        watchdog.resume()

        // Both pipes are emptied at the same time, or a full one would stall the tool.
        let errorText = Mutex(Data())
        let group = DispatchGroup()
        let errorHandle = errors.fileHandleForReading.fileDescriptor
        DispatchQueue.global().async(group: group) {
            let data = drain(errorHandle, limit: 1 << 20)
            errorText.withLock { $0 = data }
        }
        let data = drain(output.fileHandleForReading.fileDescriptor, limit: maximumBytes)
        process.waitUntilExit()
        stop.finish()
        watchdog.cancel()
        group.wait()
        didTimeOut.store(stop.didStop, ordering: .relaxed)
        return Output(
            status: process.terminationStatus, data: data,
            errors: String(decoding: errorText.withLock(\.self), as: UTF8.self),
            didTimeOut: didTimeOut.load(ordering: .relaxed)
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

    /// Ends a tool that takes too long, but never one that's already gone.
    private final class StopFlag: Sendable {
        private let state = Mutex((isDone: false, didStop: false))

        func stop(_ pid: Int32) {
            state.withLock { state in
                guard !state.isDone else { return }
                state.didStop = true
                kill(pid, SIGKILL)
            }
        }

        func finish() {
            state.withLock { $0.isDone = true }
        }

        var didStop: Bool {
            state.withLock(\.didStop)
        }
    }

    private static func drain(_ descriptor: Int32, limit: Int) -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return data }
            // Keep reading past the limit, so the tool can finish.
            if data.count < limit { data.append(contentsOf: buffer[..<count]) }
        }
    }
}
