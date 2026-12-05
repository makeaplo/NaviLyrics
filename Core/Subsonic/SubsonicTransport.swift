import Foundation

nonisolated extension Error {
    /// True when the error represents Swift task cancellation or a cancelled URLSession request
    /// (for example `URLError(.cancelled)` / `NSURLErrorCancelled` when switching tabs).
    var isRequestCancellation: Bool {
        if self is CancellationError {
            return true
        }
        if let urlError = self as? URLError, urlError.code == .cancelled {
            return true
        }
        let nsError = self as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
    }
}

@MainActor
protocol SubsonicTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, URLResponse)
}

struct URLSessionSubsonicTransport: SubsonicTransport {
    let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch {
            if error.isRequestCancellation || Task.isCancelled {
                throw CancellationError()
            }
            throw error
        }
    }
}
