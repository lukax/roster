import Foundation

// For fixed loopback URLs only. Do not carry a local request (or its credentials)
// to another listener, a web proxy, or a redirect destination.
enum LoopbackHTTP {
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func session(timeout: TimeInterval, resourceTimeout: TimeInterval? = nil) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = resourceTimeout ?? timeout
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }

    static func data(from url: URL, session: URLSession, limit: Int) async throws -> Data {
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard response.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        return try await withTaskCancellationHandler {
            var body = Data()
            for try await byte in bytes {
                guard body.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                body.append(byte)
            }
            try Task.checkCancellation()
            return body
        } onCancel: { bytes.task.cancel() }
    }
}
