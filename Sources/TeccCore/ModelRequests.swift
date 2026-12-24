import Foundation

/// Sends a request, and returns the body and status of the answer.
typealias ModelHTTP = @Sendable (URLRequest) async throws -> (Data, Int)

/// Sends the requests of a `ComputerModel`, whichever service it is.
struct ModelRequests: Sendable {
    private static let timeLimit = Duration.seconds(60)
    /// Before the second and the third try.
    private static let pauses: [Duration] = [.milliseconds(500), .milliseconds(1500)]
    private static let longestReason = 200

    let clock: any Clock<Duration>
    let http: ModelHTTP

    /// Ephemeral: no picture or answer is written to disk.
    static func overTheInternet() -> ModelHTTP {
        let session = URLSession(configuration: .ephemeral)
        return { request in
            let (data, response) = try await session.data(for: request, delegate: NoRedirect())
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
        }
    }

    /// Trying again is safe here: no step has been done yet.
    func send(_ request: URLRequest) async throws -> (Data, Int) {
        for pause in Self.pauses {
            do {
                let answer = try await sendOnce(request)
                guard answer.1 == 429 || answer.1 >= 500 else { return answer }
            } catch ComputerModelError.noConnection {}
            try await clock.sleep(for: pause)
        }
        return try await sendOnce(request)
    }

    private func sendOnce(_ request: URLRequest) async throws -> (Data, Int) {
        try Task.checkCancellation()
        return try await withThrowingTaskGroup(of: (Data, Int).self) { group in
            defer { group.cancelAll() }
            group.addTask { [http] in
                do {
                    return try await http(request)
                } catch {
                    try Task.checkCancellation()
                    throw (error as? URLError)?.code == .timedOut ? ComputerModelError.timedOut : .noConnection
                }
            }
            group.addTask { [clock] in
                try await clock.sleep(for: Self.timeLimit)
                throw ComputerModelError.timedOut
            }
            return try await group.next()!
        }
    }

    /// One short line without the key, for text that others wrote.
    static func clean(_ text: String, key: String) -> String {
        // The key goes first: cutting the text could leave half of it.
        ApprovalText.cleaned(text.replacingOccurrences(of: key, with: "[key]"), limit: longestReason) ?? ""
    }
}

/// The key travels in a header, which must not follow to another address.
private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}
