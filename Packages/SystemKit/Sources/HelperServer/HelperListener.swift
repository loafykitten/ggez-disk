import Foundation
import HelperKit
import os
import Synchronization

/// Accepts the app's connections, and nobody else's.
public final class HelperListener: NSObject, NSXPCListenerDelegate, Sendable {
    private let requirement: String
    private let jobs: HelperJobs
    private let onIdle: @Sendable () -> Void
    private let idleTime: TimeInterval
    /// Open connections, and a number that changes with each one so an old timer can't end a new one.
    private let state = Mutex((open: 0, generation: 0))

    public init(
        requirement: String, jobs: HelperJobs = HelperJobs(), idleTime: TimeInterval = 30,
        onIdle: @escaping @Sendable () -> Void
    ) {
        self.requirement = requirement
        self.jobs = jobs
        self.idleTime = idleTime
        self.onIdle = onIdle
    }

    public func start(_ listener: NSXPCListener) {
        // Checked by macOS for every message, before any of our code sees it.
        listener.setConnectionCodeSigningRequirement(requirement)
        listener.delegate = self
        listener.resume()
        scheduleIdleCheck()
    }

    public func listener(_: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        state.withLock {
            $0.open += 1
            $0.generation += 1
        }
        let session = HelperSession(jobs: jobs)
        connection.exportedInterface = NSXPCInterface(with: HelperService.self)
        connection.exportedObject = session
        connection.invalidationHandler = { [weak self] in
            // A recording must not outlive the app that asked for it.
            session.end()
            self?.connectionEnded()
        }
        connection.resume()
        return true
    }

    private func connectionEnded() {
        state.withLock {
            $0.open -= 1
            $0.generation += 1
        }
        scheduleIdleCheck()
    }

    private func scheduleIdleCheck() {
        let generation = state.withLock(\.generation)
        DispatchQueue.global().asyncAfter(deadline: .now() + idleTime) { [weak self] in
            guard let self, state.withLock({ $0.open == 0 && $0.generation == generation }) else { return }
            onIdle()
        }
    }
}

/// One connection.
final class HelperSession: NSObject, HelperService, Sendable {
    private static let log = Logger(subsystem: Helper.label, category: "jobs")
    private let jobs: HelperJobs
    private struct Recording {
        var recorder: TraceRecorder?
        /// The app is gone. A job that was still waiting must not start anything now.
        var hasEnded = false
    }

    private let recording = Mutex(Recording())

    init(jobs: HelperJobs) {
        self.jobs = jobs
    }

    func perform(_ job: Data, reply: @escaping @Sendable (Data?, Data?) -> Void) {
        guard job.count < 1 << 20, let job = try? JSONDecoder().decode(HelperJob.self, from: job) else {
            reply(nil, try? JSONEncoder().encode(HelperError("The helper doesn't know that job.")))
            return
        }
        Self.log.info("job: \(String(describing: job), privacy: .private)")
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                try reply(answer(job), nil)
            } catch {
                let problem = error as? HelperError ?? HelperError(error.localizedDescription)
                reply(nil, try? JSONEncoder().encode(problem))
            }
        }
    }

    private func answer(_ job: HelperJob) throws -> Data {
        let encoder = JSONEncoder()
        switch job {
        case .startRecording:
            try recording.withLock { recording in
                guard !recording.hasEnded else { throw HelperError("The app disconnected.") }
                guard recording.recorder == nil else { throw HelperError("A recording is already running.") }
                recording.recorder = try TraceRecorder()
            }
            return try encoder.encode(true)
        case .stopRecording:
            let running = recording.withLock { recording in
                defer { recording.recorder = nil }
                return recording.recorder
            }
            guard let running else { throw HelperError("No recording is running.") }
            return try encoder.encode(running.stop())
        default: return try jobs.run(job, encoder: encoder)
        }
    }

    func end() {
        let running = recording.withLock { recording in
            defer { recording = Recording(recorder: nil, hasEnded: true) }
            return recording.recorder
        }
        _ = running?.stop()
    }
}
