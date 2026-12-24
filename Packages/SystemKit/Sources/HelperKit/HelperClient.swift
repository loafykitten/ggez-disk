import Foundation
import Synchronization

/// The app's end of the connection.
public final class HelperClient: Sendable {
    /// Safe to use from any thread, although it isn't marked so.
    private nonisolated(unsafe) let connection: NSXPCConnection

    /// `requirement`: what the program at the other end must be signed as.
    public init(requirement: String, connection: NSXPCConnection? = nil) {
        let connection = connection ?? NSXPCConnection(machServiceName: Helper.label, options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(with: HelperService.self)
        connection.setCodeSigningRequirement(requirement)
        connection.resume()
        self.connection = connection
    }

    public func close() {
        connection.invalidate()
    }

    public func run<Answer: Decodable & Sendable>(
        _ job: HelperJob,
        as _: Answer.Type = Answer.self
    ) async throws -> Answer {
        let message = try JSONEncoder().encode(job)
        let data: Data = try await withCheckedThrowingContinuation { continuation in
            let once = Once(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                once.resume(with: .failure(HelperError("The helper didn't answer. \(error.localizedDescription)")))
            } as? any HelperService
            guard let proxy else {
                once.resume(with: .failure(HelperError("The helper didn't answer.")))
                return
            }
            proxy.perform(message) { answer, problem in
                if let answer {
                    once.resume(with: .success(answer))
                } else {
                    let error = problem.flatMap { try? JSONDecoder().decode(HelperError.self, from: $0) }
                    once.resume(with: .failure(error ?? HelperError("The helper couldn't do that.")))
                }
            }
        }
        return try JSONDecoder().decode(Answer.self, from: data)
    }

    /// The error handler and the answer could in theory both arrive.
    private final class Once: Sendable {
        private let continuation: Mutex<CheckedContinuation<Data, any Error>?>

        init(_ continuation: CheckedContinuation<Data, any Error>) {
            self.continuation = Mutex(continuation)
        }

        func resume(with result: Result<Data, HelperError>) {
            let waiting = continuation.withLock { value in
                defer { value = nil }
                return value
            }
            waiting?.resume(with: result.mapError { $0 as any Error })
        }
    }
}
