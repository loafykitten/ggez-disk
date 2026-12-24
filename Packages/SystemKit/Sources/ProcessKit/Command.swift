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
    ///
    /// Started and collected here rather than with Foundation's `Process`, which collects a finished
    /// tool on its own. Its number could then belong to someone else by the time we want to end it.
    public static func runBlocking(
        _ program: String, _ arguments: [String], timeout: TimeInterval = 20, maximumBytes: Int = 64 << 20
    ) -> Output {
        precondition(program.hasPrefix("/"))
        let deadline = ContinuousClock.now + .seconds(timeout)
        guard var streams = Streams(limits: (maximumBytes, 1 << 20)) else { return failed(errno) }
        var pid: pid_t = 0
        let problem = start(program, arguments, streams, &pid)
        streams.closeWriters()
        guard problem == 0 else {
            streams.closeReaders()
            return failed(problem)
        }

        // Both pipes are emptied as they fill, or a full one would stall the tool.
        var didTimeOut = false
        while !streams.areDone {
            guard deadline > .now else {
                didTimeOut = true
                break
            }
            streams.read(until: deadline)
        }
        // A tool can close its output and still not end. Until it's collected here, its number is its own.
        var status: Int32 = 0
        while !didTimeOut {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid { break }
            // Someone else collected it, so how it went is lost.
            if result < 0, errno != EINTR {
                status = 0xFF00
                break
            }
            if deadline <= .now { didTimeOut = true } else { usleep(1000) }
        }
        if didTimeOut {
            // With everything it started.
            kill(-pid, SIGKILL)
            kill(pid, SIGKILL)
            while waitpid(pid, &status, 0) < 0, errno == EINTR {}
        }
        streams.closeReaders()
        let hasExited = status & 0x7F == 0
        return Output(
            status: hasExited ? (status >> 8) & 0xFF : -(status & 0x7F), data: streams.output.data,
            errors: String(decoding: streams.errors.data, as: UTF8.self), didTimeOut: didTimeOut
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

    private static func failed(_ code: Int32) -> Output {
        Output(status: -1, data: Data(), errors: String(cString: strerror(code)), didTimeOut: false)
    }

    private static func start(
        _ program: String,
        _ arguments: [String],
        _ streams: Streams,
        _ pid: inout pid_t
    ) -> Int32 {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, streams.output.writer, 1)
        posix_spawn_file_actions_adddup2(&actions, streams.errors.writer, 2)
        posix_spawn_file_actions_addchdir(&actions, "/")
        // Its own group, none of our files, and none of our signal settings.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var all = sigset_t(), none = sigset_t()
        sigfillset(&all)
        sigemptyset(&none)
        posix_spawnattr_setsigdefault(&attributes, &all)
        posix_spawnattr_setsigmask(&attributes, &none)

        var argumentList: [UnsafeMutablePointer<CChar>?] = ([program] + arguments).map { strdup($0) } + [nil]
        // Fixed, so the output doesn't depend on the user's language or shell setup.
        let settings: [String] = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL=C", "LANG=C"]
        var environment: [UnsafeMutablePointer<CChar>?] = settings.map { strdup($0) } + [nil]
        defer { (argumentList + environment).forEach { free($0) } }
        return posix_spawn(&pid, program, &actions, &attributes, &argumentList, &environment)
    }

    private struct Stream {
        var reader: Int32
        var writer: Int32
        let limit: Int
        var data = Data()
        var isDone = false

        init?(limit: Int) {
            var ends: [Int32] = [-1, -1]
            guard pipe(&ends) == 0 else { return nil }
            (reader, writer) = (ends[0], ends[1])
            self.limit = limit
            for end in ends {
                _ = fcntl(end, F_SETFD, FD_CLOEXEC)
            }
        }

        mutating func read(_ buffer: inout [UInt8]) {
            let count = Darwin.read(reader, &buffer, buffer.count)
            if count < 0, errno == EINTR { return }
            guard count > 0 else {
                isDone = true
                return
            }
            // Keep reading past the limit, so the tool can finish.
            if data.count < limit { data.append(contentsOf: buffer[..<count]) }
        }
    }

    private struct Streams {
        var output: Stream
        var errors: Stream
        private var buffer = [UInt8](repeating: 0, count: 1 << 16)

        init?(limits: (Int, Int)) {
            guard let output = Stream(limit: limits.0) else { return nil }
            guard let errors = Stream(limit: limits.1) else {
                close(output.reader)
                close(output.writer)
                return nil
            }
            (self.output, self.errors) = (output, errors)
        }

        var areDone: Bool {
            output.isDone && errors.isDone
        }

        mutating func read(until deadline: ContinuousClock.Instant) {
            let left = (deadline - .now).components
            let wait = Int32(clamping: max(0, left.seconds * 1000 + left.attoseconds / 1_000_000_000_000_000) + 1)
            var polls = [output, errors]
                .map { pollfd(fd: $0.isDone ? -1 : $0.reader, events: Int16(POLLIN), revents: 0) }
            guard poll(&polls, 2, wait) > 0 else { return }
            if polls[0].revents != 0 { output.read(&buffer) }
            if polls[1].revents != 0 { errors.read(&buffer) }
        }

        func closeWriters() {
            close(output.writer)
            close(errors.writer)
        }

        func closeReaders() {
            close(output.reader)
            close(errors.reader)
        }
    }
}
