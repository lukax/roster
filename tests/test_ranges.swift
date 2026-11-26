import Foundation
import Darwin

// From the repository root (macOS):
// (set -eu; d=$(mktemp -d); trap 'rm -rf "$d"' EXIT; xcrun swiftc -target "$(uname -m)-apple-macosx14.0" -swift-version 5 Hub.swift StarterModels.swift Downloads.swift DownloadQueue.swift Dashboard.swift ExternalTransfer.swift tests/test_ranges.swift -o "$d/ranges"; "$d/ranges")
// Expected: "range downloads: OK"; no Hub connection, user model directory or model weights.
private struct Failure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
private func require(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try value() else { throw Failure(message: message) }
}
private func rejects(_ reason: String, _ run: () async throws -> Void) async throws {
    do { try await run() } catch { return }
    throw Failure(message: "Unexpected success: \(reason)")
}

private let body = Data((0..<96_031).map { UInt8(truncatingIfNeeded: ($0 * 197) ^ ($0 >> 5)) })
private let prefixCount = 32_781
private let previous = Data("completed sibling".utf8)
private let selection = [HubFile(path: "first.bin", bytes: Int64(previous.count)), HubFile(path: "sub/weights.bin", bytes: Int64(body.count))]
private let revision = String(repeating: "a", count: 40)

// Intercept the real URLSessionDataTask; the app's response delegate and disk writer run unchanged.
private final class Script: @unchecked Sendable {
    enum Reply { case stall, range, misaligned, oversized, wrongLength, changedFull, full }
    private let lock = NSLock()
    private var reply = Reply.stall
    private var requests = [String]()
    func set(_ value: Reply) { lock.withLock { reply = value; requests = [] } }
    func request(_ range: String?) -> Reply { lock.withLock { requests.append(range ?? "no range"); return reply } }
    var ranges: [String] { lock.withLock { requests } }
}
private final class FixtureProtocol: URLProtocol {
    static let script = Script()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let range = request.value(forHTTPHeaderField: "Range")
        let mode = Self.script.request(range)
        precondition(request.url?.path.hasSuffix("/sub/weights.bin") == true && request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let offset = range.flatMap { $0.hasPrefix("bytes=") && $0.hasSuffix("-") ? Int($0.dropFirst(6).dropLast()) : nil } ?? 0
        precondition((0..<body.count).contains(offset))
        var status = 200, headers = ["Content-Type": "application/octet-stream"]
        var payload = body
        switch mode {
        case .stall:
            headers["Content-Length"] = String(body.count)
            payload = body.prefix(prefixCount)
        case .changedFull: payload[0] ^= 0xff
        case .full: break
        case .range, .misaligned, .oversized, .wrongLength:
            status = 206
            headers["Content-Range"] = "bytes \(offset + (mode == .misaligned ? 1 : 0))-\(body.count - 1)/\(body.count)"
            payload = Data(body.dropFirst(offset))
            if mode == .oversized { payload.append(0xff) }
            if mode == .wrongLength { headers["Content-Length"] = String(payload.count - 1) }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: payload)
        if mode != .stall { client!.urlProtocolDidFinishLoading(self) }
    }
    // A stalled request deliberately has no terminal callback until URLSession cancels it.
    override func stopLoading() {}
}

private func fetch(_ root: URL, files: [HubFile] = selection, sha: String = revision, namespace: [HubFile]? = nil,
                   progress: @escaping @Sendable (Hub.Transfer) -> Void = { _ in }) async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [FixtureProtocol.self]
    try await Hub.fetch(files, repo: ["fixture", "tiny"], sha: sha, root: root, namespace: namespace, configuration: config, progress: progress)
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values = [Hub.Transfer]()
    func record(_ value: Hub.Transfer) { lock.withLock { values.append(value) } }
    func check(start: Int, end: Int) throws {
        let events = lock.withLock { values }
        try require(events.first?.received == Int64(start) && events.last?.received == Int64(end), "Incorrect selection baseline or completion")
        try require(events.allSatisfy { $0.total == Int64(end) }, "Total omitted a completed file")
        try require(zip(events, events.dropFirst()).allSatisfy { $0.received <= $1.received }, "Selection progress went backwards")
    }
}

private func exercise(_ root: URL, fullResponse: Bool) async throws {
    let fm = FileManager.default, script = FixtureProtocol.script
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    try previous.write(to: root.appendingPathComponent("first.bin"))
    let dest = root.appendingPathComponent("sub/weights.bin")
    script.set(.stall)
    let (events, sink) = AsyncStream<Hub.Transfer>.makeStream()
    let running = Task {
        defer { sink.finish() }
        try await fetch(root) { sink.yield($0) }
    }
    defer { running.cancel() }
    var gotBytes = false
    for await event in events where event.received > Int64(previous.count) { gotBytes = true; break }
    if !gotBytes { try await running.value; throw Failure(message: "No partial progress before completion") }
    try await rejects("second writer") { try await fetch(root) }
    running.cancel()
    do { try await running.value; throw Failure(message: "Pause completed without cancellation") }
    catch is CancellationError { }
    try require(script.ranges == ["no range"], "Concurrent writer issued a request")
    try require(!fm.fileExists(atPath: dest.path), "Cancellation published an incomplete file")
    let staging = root.appendingPathComponent(".localmodels-partials")
    let parts = try fm.contentsOfDirectory(at: staging, includingPropertiesForKeys: nil).filter { $0.pathExtension == "part" }
    try require(parts.count == 1, "Expected one resumable partial")
    let part = parts[0], saved = try Data(contentsOf: part)
    try require(!saved.isEmpty && saved.count <= prefixCount && body.starts(with: saved), "Partial is not the transferred prefix")
    let range = "bytes=\(saved.count)-", start = previous.count + saved.count, end = previous.count + body.count

    // Failed responses must leave the same prefix for the next (new session) request.
    for mode in [Script.Reply.misaligned, .oversized, .wrongLength, .changedFull] {
        script.set(mode)
        try await rejects("bad response: \(mode)") { try await fetch(root) }
        try require(script.ranges == [range], "Wrong restart offset for \(mode)")
        try require(try Data(contentsOf: part) == saved && !fm.fileExists(atPath: dest.path), "Bad response altered/published partial: \(mode)")
    }
    script.set(.misaligned)
    try await rejects("partial from another revision") { try await fetch(root, sha: String(repeating: "b", count: 40)) }
    try require(script.ranges == ["no range"], "Partial crossed revision boundary")

    let alias = root.appendingPathComponent("alias")
    try fm.linkItem(at: part, to: alias)
    script.set(.range)
    try await rejects("hard-linked partial") { try await fetch(root) }
    try require(script.ranges.isEmpty, "Requested a hard-linked partial")
    try require(try Data(contentsOf: alias) == saved, "Wrote through a hard link")
    try fm.removeItem(at: alias)
    try fm.createSymbolicLink(at: dest, withDestinationURL: part)
    try await rejects("destination symlink") { try await fetch(root) }
    try require(script.ranges.isEmpty, "Requested a symlink destination")
    try fm.removeItem(at: dest)
    try await rejects("reserved staging path") { try await fetch(root, files: [.init(path: ".LOCALMODELS-partials/mine", bytes: 1)]) }
    try await rejects("unselected case collision") {
        try await fetch(root, namespace: selection + [.init(path: "Sub/WEIGHTS.bin", bytes: Int64(body.count))])
    }
    try require(script.ranges.isEmpty, "Requested colliding path")

    var expectedRange = range, expectedStart = start
    if !fullResponse {
        // Create an unrelated destination AFTER preflight, prove exclusive publication leaves it
        // untouched, then reopen the resulting full-sized (but unpublished) partial.
        let sentinel = Data("keep this file".utf8)
        try await rejects("destination appeared during transfer") {
            try await fetch(root) { value in
                if value.received == Int64(start) { try! sentinel.write(to: dest, options: .withoutOverwriting) }
            }
        }
        try require(script.ranges == [range], "Did not exercise publication race")
        try require(try Data(contentsOf: dest) == sentinel, "Destination was clobbered")
        try require(try Data(contentsOf: part) == body, "Range body assembled incorrectly")
        try fm.removeItem(at: dest)
        expectedRange = "bytes=\(body.count - 1)-"; expectedStart = end
    }
    script.set(fullResponse ? .full : .range)
    let log = ProgressLog()
    try await fetch(root) { log.record($0) }
    try require(script.ranges == [expectedRange], "Resume request did not match actual partial length")
    try log.check(start: expectedStart, end: end)
    try require(try Data(contentsOf: dest) == body && !fm.fileExists(atPath: part.path), "Published body differs from fixture")
    let reused = ProgressLog()
    script.set(.range)
    try await fetch(root) { reused.record($0) }
    try reused.check(start: end, end: end)
    try require(script.ranges.isEmpty, "Re-downloaded a completed file")
}

@main private enum RangeTests {
    static func main() async throws {
        alarm(20) // Fail a hung cancellation/receiver rather than leaving the fixture running.
        setenv("HF_TOKEN", "offline-fixture", 1)
        let fm = FileManager.default
        guard let tmp = realpath(fm.temporaryDirectory.path, nil) else { throw Failure(message: "Cannot resolve fixture directory") }
        defer { free(tmp) }
        let root = URL(fileURLWithPath: String(cString: tmp), isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try await exercise(root.appendingPathComponent("range"), fullResponse: false)
        try await exercise(root.appendingPathComponent("full"), fullResponse: true)
        print("range downloads: OK")
    }
}
