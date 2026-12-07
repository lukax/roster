import Foundation

struct AppVersion: Comparable, Codable, CustomStringConvertible {
    private let major: UInt
    private let minor: UInt
    private let patch: UInt

    init?(installed: String) {
        self.init(components: installed[...], allowMissingPatch: true)
    }

    init?(tag: String) {
        guard tag.first == "v" else { return nil }
        self.init(components: tag.dropFirst(), allowMissingPatch: false)
    }

    private init?(components: Substring, allowMissingPatch: Bool) {
        let parts = components.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        func number(_ part: Substring) -> UInt? {
            guard !part.isEmpty, part == "0" || part.first != "0",
                  part.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
            return UInt(part)
        }
        guard parts.count == 3 || (allowMissingPatch && parts.count == 2),
              let major = number(parts[0]), let minor = number(parts[1]),
              let patch = parts.count == 3 ? number(parts[2]) : 0 else { return nil }
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        guard let version = Self(installed: try value.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: value, debugDescription: "Invalid app version")
        }
        self = version
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        try value.encode(description)
    }
}

enum AppRelease {
    private typealias Failure = RuntimeRelease.Failure
    private static let endpoint = URL(string: "https://api.github.com/repos/lukax/roster/releases/latest")!
    private static let byteLimit = 256 * 1024

    private struct Metadata: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
    }

    static func decode(_ data: Data) throws -> AppVersion {
        guard data.count <= byteLimit, let release = try? JSONDecoder().decode(Metadata.self, from: data),
              !release.draft, !release.prerelease, let version = AppVersion(tag: release.tag_name) else { throw Failure.malformed }
        return version
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func fetch() async throws -> AppVersion {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        config.httpAdditionalHeaders = ["User-Agent": "Roster-App-Check", "Accept": "application/vnd.github+json"]
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            let (stream, response) = try await session.bytes(from: endpoint)
            guard let http = response as? HTTPURLResponse, http.url == endpoint else { throw Failure.unavailable }
            try RuntimeRelease.validate(status: http.statusCode)
            guard http.expectedContentLength <= byteLimit else { throw Failure.malformed }
            var data = Data()
            for try await byte in stream {
                guard data.count < byteLimit else { throw Failure.malformed }
                data.append(byte)
            }
            return try decode(data)
        } catch let error as URLError {
            switch error.code {
            case .notConnectedToInternet, .networkConnectionLost: throw Failure.offline
            case .timedOut: throw Failure.timeout
            default: throw Failure.unavailable
            }
        }
    }
}
