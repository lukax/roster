import Foundation

private let version = AppVersion(tag: "v1.3.0")!
private let name = "Roster-1.3.0-macOS-arm64.dmg"
private let release = "https://api.github.com/repos/lukax/roster/releases/tags/v1.3.0"
private let image = "https://github.com/lukax/roster/releases/download/v1.3.0/\(name)"
private let digest = "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad" // abc

private struct Reply {
    var status = 200
    var finalURL: URL?
    var headers = [String: String]()
    var chunks: [Data]
    var stall: (() -> Void)?
}

private final class Routes: @unchecked Sendable {
    private let lock = NSLock()
    private var routes = [String: Reply]()
    func install(_ routes: [String: Reply]) { lock.withLock { self.routes = routes } }
    func reply(to url: URL) -> Reply {
        lock.withLock {
            guard let reply = routes[url.absoluteString] else { fatalError("Unexpected request: \(url)") }
            return reply
        }
    }
}

private final class ReleaseProtocol: URLProtocol {
    static let routes = Routes()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let url = request.url!, reply = Self.routes.reply(to: url)
        let response = HTTPURLResponse(url: reply.finalURL ?? url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        for chunk in reply.chunks { client!.urlProtocol(self, didLoad: chunk) }
        if let stall = reply.stall { stall() } else { client!.urlProtocolDidFinishLoading(self) }
    }
    override func stopLoading() {}
}

@main enum AppUpdateDownloadChecks {
    static func main() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let dest = root.appendingPathComponent("verified.dmg")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReleaseProtocol.self]
        let asset: [String: Any] = ["name": name, "state": "uploaded", "browser_download_url": image, "size": 3, "digest": digest]
        let valid: [String: Any] = ["draft": false, "prerelease": false, "tag_name": "v1.3.0", "assets": [asset]]
        func metadata(_ json: [String: Any]) throws -> Reply {
            Reply(chunks: [try JSONSerialization.data(withJSONObject: json)])
        }
        let official = try metadata(valid)
        let cdn = URL(string: "https://release-assets.githubusercontent.com/github-production-release-asset/123/456?sig=fixture")!
        let payload = Reply(finalURL: cdn, chunks: [Data("a".utf8), Data("bc".utf8)])
        func fetch(_ routes: [String: Reply]) async throws {
            ReleaseProtocol.routes.install(routes)
            try await AppUpdateDownload.fetch(version: version, to: dest, configuration: config)
        }
        func reject(_ routes: [String: Reply], _ reason: String) async throws {
            do { try await fetch(routes); fatalError("Accepted \(reason)") } catch { }
            let files = try fm.contentsOfDirectory(atPath: root.path)
            precondition(files.isEmpty, "Left files after rejecting \(reason)")
        }
        try await fetch([release: official, image: payload])
        let data = try Data(contentsOf: dest)
        precondition(data == Data("abc".utf8))
        try Data("existing file".utf8).write(to: dest)
        do { try await fetch([release: official, image: payload]); fatalError("Overwrote existing destination") } catch { }
        let preserved = try Data(contentsOf: dest)
        precondition(preserved == Data("existing file".utf8))
        try fm.removeItem(at: dest)

        for (key, value): (String, Any) in [("draft", true), ("prerelease", true), ("tag_name", "v1.2.0"), ("assets", [asset, asset]), ("assets", [])] {
            var json = valid; json[key] = value
            try await reject([release: try metadata(json)], "bad release \(key)")
        }
        for (key, value): (String, Any) in [("name", "Roster.dmg"), ("state", "starter"), ("size", 0), ("size", 1_073_741_824),
            ("browser_download_url", image + "?mirror=1"), ("browser_download_url", image.replacingOccurrences(of: "lukax/", with: "other/")),
            ("digest", NSNull()), ("digest", String(digest.dropLast())), ("digest", String(digest.dropLast()) + "g"), ("digest", digest.replacingOccurrences(of: "sha256", with: "sha512"))] {
            var bad = asset, json = valid; bad[key] = value; json["assets"] = [bad]
            try await reject([release: try metadata(json)], "bad asset \(key)")
        }
        var oversized = valid; oversized["body"] = String(repeating: "a", count: 256 * 1024)
        try await reject([release: try metadata(oversized)], "oversized metadata body")
        for reply in [Reply(chunks: [Data("ab".utf8)]), Reply(chunks: [Data("ab".utf8), Data("cd".utf8)]),
                      Reply(chunks: [Data("abd".utf8)]), Reply(headers: ["Content-Length": "4"], chunks: payload.chunks),
                      Reply(status: 206, chunks: payload.chunks), Reply(status: 302, chunks: payload.chunks)] {
            try await reject([release: official, image: reply], "incorrect image response")
        }
        precondition(AppUpdateDownload.permittedAssetRedirect(cdn))
        for invalid in ["http://release-assets.githubusercontent.com/github-production-release-asset/1",
                        "https://release-assets.githubusercontent.com.invalid/github-production-release-asset/1",
                        "https://x@release-assets.githubusercontent.com/github-production-release-asset/1",
                        "https://release-assets.githubusercontent.com:8443/github-production-release-asset/1",
                        "https://release-assets.githubusercontent.com/other/1", image] {
            precondition(!AppUpdateDownload.permittedAssetRedirect(URL(string: invalid)!))
        }
        let (starts, signal) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { signal.finish() }
            try await fetch([release: official, image: Reply(chunks: [Data("a".utf8)], stall: { signal.yield(()) })])
        }
        var events = starts.makeAsyncIterator()
        _ = await events.next()
        task.cancel()
        do { try await task.value; fatalError("Published cancelled image") } catch is CancellationError { }
        let remaining = try fm.contentsOfDirectory(atPath: root.path)
        precondition(remaining.isEmpty)
        print("Verified exact-tag metadata, trusted asset URLs, bounded transfer, digest and cancellation cleanup.")
    }
}
