import CryptoKit
import Darwin
import Foundation

enum AppUpdateDownload {
    private static let metadataLimit = 256 * 1024
    private static let imageLimit = 256 * 1024 * 1024

    private enum Failure: LocalizedError {
        case metadata, response, integrity

        var errorDescription: String? {
            switch self {
            case .metadata: return "The release doesn’t list a verifiable Roster disk image."
            case .response: return "GitHub didn’t return the expected release download."
            case .integrity: return "The disk image doesn’t match the published size or SHA-256 digest."
            }
        }
    }

    private struct Release: Decodable {
        struct Asset: Decodable {
            let name, state, browser_download_url: String
            let size: Int
            let digest: String?
        }
        let tag_name: String
        let draft, prerelease: Bool
        let assets: [Asset]
    }

    private static func asset(in metadata: Data, version: AppVersion) throws -> (url: URL, size: Int, hash: String) {
        let tag = "v\(version)", name = "Roster-\(version)-macOS-arm64.dmg"
        let url = URL(string: "https://github.com/lukax/roster/releases/download/\(tag)/\(name)")!
        guard let release = try? JSONDecoder().decode(Release.self, from: metadata),
              !release.draft, !release.prerelease, release.tag_name == tag else { throw Failure.metadata }
        var matches = release.assets.lazy.filter { $0.name == name }.makeIterator()
        guard let asset = matches.next(), matches.next() == nil, asset.state == "uploaded",
              asset.browser_download_url == url.absoluteString, (1...imageLimit).contains(asset.size),
              let digest = asset.digest, digest.hasPrefix("sha256:") else { throw Failure.metadata }
        let hash = digest.dropFirst(7)
        guard hash.utf8.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure.metadata
        }
        return (url, asset.size, String(hash))
    }

    static func permittedAssetRedirect(_ url: URL) -> Bool {
        url.scheme == "https" && url.user == nil && url.password == nil && url.port == nil && url.fragment == nil &&
        url.host == "release-assets.githubusercontent.com" && url.path.hasPrefix("/github-production-release-asset/")
    }

    // One request per delegate. URLSession delivers response, chunks and completion serially.
    private final class Receiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let origin: URL, limit: Int, isImage: Bool
        let consume: (Data) throws -> Void
        private var received = 0, accepted = false
        private var failure: Error?
        private var completion: CheckedContinuation<Void, Error>?
        private let startLock = NSLock()
        private var cancelled = false

        init(_ url: URL, limit: Int, isImage: Bool, consume: @escaping (Data) throws -> Void) {
            origin = url; self.limit = limit; self.isImage = isImage; self.consume = consume
        }

        func run(configuration: URLSessionConfiguration) async throws {
            try Task.checkCancellation()
            let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            var request = URLRequest(url: origin)
            request.setValue(isImage ? "application/octet-stream" : "application/vnd.github+json", forHTTPHeaderField: "Accept")
            request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            let task = session.dataTask(with: request)
            do {
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { continuation in
                        startLock.withLock {
                            completion = continuation
                            task.resume()
                            if cancelled { task.cancel() }
                        }
                    }
                } onCancel: {
                    self.startLock.withLock {
                        self.cancelled = true
                        if self.completion != nil { task.cancel() }
                    }
                }
            } catch {
                try Task.checkCancellation()
                throw error
            }
            try Task.checkCancellation()
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(isImage && request.url.map(permittedAssetRedirect) == true ? request : nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let length = response.expectedContentLength
            guard let http = response as? HTTPURLResponse, http.statusCode == 200, let url = http.url,
                  url == origin || (isImage && permittedAssetRedirect(url)),
                  http.value(forHTTPHeaderField: "Content-Range") == nil, length <= limit,
                  !isImage || length < 0 || length == limit else {
                failure = Failure.response; completionHandler(.cancel); return
            }
            accepted = true
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard accepted, failure == nil else { return }
            do {
                guard data.count <= limit - received else { throw Failure.integrity }
                try consume(data)
                received += data.count
            } catch { failure = error; dataTask.cancel() }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let cause = failure ?? error { completion?.resume(throwing: cause) }
            else if !accepted || (isImage && received != limit) { completion?.resume(throwing: Failure.integrity) }
            else { completion?.resume() }
        }
    }

    static func fetch(version: AppVersion, to destination: URL) async throws {
        try await fetch(version: version, to: destination, configuration: .ephemeral)
    }

    static func fetch(version: AppVersion, to destination: URL, configuration: URLSessionConfiguration) async throws {
        guard destination.isFileURL else { throw CocoaError(.fileWriteUnsupportedScheme) }
        configuration.urlCredentialStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 600
        configuration.httpAdditionalHeaders = ["User-Agent": "Roster-App-Update"]

        let endpoint = URL(string: "https://api.github.com/repos/lukax/roster/releases/tags/v\(version)")!
        var metadata = Data()
        try await Receiver(endpoint, limit: metadataLimit, isImage: false) { metadata.append($0) }.run(configuration: configuration)
        let image = try asset(in: metadata, version: version)

        // Never expose an unverified or partial file at the destination, or clobber an existing file.
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".roster-\(UUID()).part")
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { _ = unlink(temporary.path) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var sha = SHA256()
        try await Receiver(image.url, limit: image.size, isImage: true) { chunk in
            try file.write(contentsOf: chunk)
            sha.update(data: chunk)
        }.run(configuration: configuration)
        guard sha.finalize().map({ String(format: "%02x", $0) }).joined() == image.hash else { throw Failure.integrity }
        try file.close()
        try Task.checkCancellation()
        guard renamex_np(temporary.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
