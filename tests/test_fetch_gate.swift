import Foundation

// These fixtures substitute only the system executables. The real policy,
// subprocess lifetime, redirect handling and streaming limits run offline.
@main struct FetchGateCheck {
    struct Failure: Error { let message: String; init(_ message: String) { self.message = message } }

    static func require(_ ok: Bool, _ message: String) throws {
        if !ok { throw Failure(message) }
    }

    enum Step {
        case lookup(String, String)
        case transfer(String, String, URL)
    }

    final class Scenario: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: ArraySlice<Step>
        private var elapsed = 0.0
        let secondsPerStep: Double

        init(_ steps: [Step], secondsPerStep: Double = 0) {
            self.steps = steps[...]
            self.secondsPerStep = secondsPerStep
        }

        func clock() -> DispatchTime {
            lock.withLock { DispatchTime(uptimeNanoseconds: 1_000_000_000) + elapsed }
        }

        func start(_ command: FetchGate.Command) throws -> Process {
            try lock.withLock {
                guard let step = steps.popFirst() else { throw Failure("Unexpected network operation") }
                elapsed += secondsPerStep
                switch step {
                case let .lookup(host, records):
                    try require(command.path == "/usr/bin/dscacheutil" && command.arguments.last == host, "Wrong DNS target")
                    return FetchGate.Command(path: "/usr/bin/printf", arguments: ["%s", records]).process()
                case let .transfer(url, peer, response):
                    let args = command.arguments
                    func value(_ option: String) -> String? {
                        args.firstIndex(of: option).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                    }
                    try require(command.path == "/usr/bin/curl" && value("--connect-to") == "::\(peer)" &&
                                value("--url") == url, "The connection must be pinned without replacing the TLS identity")
                    let forbidden = ["--location", "--insecure", "--netrc", "--user", "--cookie", "--cookie-jar"]
                    try require(args.first == "--disable" && value("--proxy") == "" && value("--noproxy") == "*" &&
                                !forbidden.contains(where: args.contains), "Ambient config, credentials, proxy, TLS or redirect policy")
                    return FetchGate.Command(path: "/bin/cat", arguments: [response.path]).process()
                }
            }
        }

        func fetch(_ url: String, timeout: TimeInterval = 5) async throws -> String {
            if secondsPerStep > 0 {
                return try await FetchGate.fetch(url, timeout: timeout, now: { self.clock() }, process: { try self.start($0) })
            }
            return try await FetchGate.fetch(url, timeout: timeout, process: { try self.start($0) })
        }
    }

    static func main() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func fixture(_ headers: String, _ body: Data = Data()) throws -> URL {
            let file = dir.appendingPathComponent(UUID().uuidString)
            try (Data(headers.utf8) + body).write(to: file)
            return file
        }

        for url in ["", "https://", "http://site.test/", "ftp://site.test/", "https://user:pw@site.test/",
                    "https://site.test/#frag", "https://site.test:65536/", "https://site.test/" + String(repeating: "x", count: 2048)] {
            try require((try? FetchGate.syntaxOnly(url)) == nil, "Invalid URL accepted: \(url.prefix(40))")
        }
        for address in ["127.0.0.1", "10.1.2.3", "192.168.0.1", "172.31.255.255", "100.127.255.255",
                        "169.254.169.254", "224.0.0.1", "255.255.255.255", "[::1]", "[fc00::1]", "[fe80::1]",
                        "[::ffff:127.0.0.1]", "[64:ff9b::1]", "[ff02::1]", "[2002:abcd::1]"] {
            do {
                _ = try await Scenario([]).fetch("https://\(address)/")
                throw Failure("Non-public literal accepted: \(address)")
            } catch FetchGateError.address { }
        }

        let first = "https://first.test/a", second = "https://second.test:8443/b?q=1"
        let public4 = "name: first.test\nip_address: 8.8.8.8\n"
        let public6 = "ipv6_address: 2001:4860:4860::8888\n"
        let moved = try fixture("HTTP/1.1 302 Found\r\nLocation: \(second)\r\nSet-Cookie: session=discard\r\n\r\n")
        let ok = "HTTP/1.1 200 OK\r\n\r\n"
        let done = try fixture("HTTP/1.1 103 Early Hints\r\n\r\n" + ok, Data("hello".utf8))
        let steps: [Step] = [.lookup("first.test", public4), .transfer(first, "8.8.8.8:443", moved),
                             .lookup("second.test", public6), .transfer(second, "[2001:4860:4860::8888]:8443", done)]
        try require(try await Scenario(steps).fetch(first) == "hello", "Redirected body")
        let literal6 = "https://[2001:4860:4860::8888]/"
        try require(try await Scenario([.transfer(literal6, "[2001:4860:4860::8888]:443", done)]).fetch(literal6) == "hello",
                    "Public IPv6 literal must remain the TLS identity")
        let relative = try fixture("HTTP/1.1 307 Redirect\r\nLocation: /elsewhere\r\n\r\n")
        do {
            _ = try await Scenario([.lookup("first.test", public4), .transfer(first, "8.8.8.8:443", relative),
                                    .lookup("first.test", public4 + "ipv6_address: ::1\n")]).fetch(first)
            throw Failure("Followed mixed public/private DNS after same-host redirect")
        } catch FetchGateError.address { }

        // No hop individually uses the budget. Together DNS and transfers do.
        do {
            _ = try await Scenario(steps, secondsPerStep: 3).fetch(first, timeout: 10)
            throw Failure("Deadline restarted between network operations")
        } catch FetchGateError.timeout { }
        for url in [first, "https://8.8.8.8/"] {
            let start = DispatchTime.now()
            do {
                _ = try await FetchGate.fetch(url, timeout: 0.1) { _ in
                    FetchGate.Command(path: "/bin/sleep", arguments: ["5"]).process()
                }
                throw Failure("A silent resolver or transfer did not time out")
            } catch FetchGateError.timeout { }
            try require(DispatchTime.now() < start + 2, "Deadline waited for child output")
        }

        let (started, signal) = AsyncStream<Void>.makeStream()
        let stalled = Task {
            defer { signal.finish() }
            return try await FetchGate.fetch(first, timeout: 3) { _ in
                signal.yield(())
                return FetchGate.Command(path: "/bin/sleep", arguments: ["5"]).process()
            }
        }
        for await _ in started { break }
        stalled.cancel()
        do {
            _ = try await stalled.value
            throw Failure("Cancelled fetch succeeded")
        } catch is CancellationError { }

        let literal = "https://8.8.8.8/"
        func bodyText(_ bytes: Data) async throws -> String {
            try await Scenario([.transfer(literal, "8.8.8.8:443", try fixture(ok, bytes))]).fetch(literal)
        }
        let oversizedHeaders = try fixture("HTTP/1.1 200 OK\r\nX-Header: " + String(repeating: "a", count: FetchGate.maxBytes) + "\r\n\r\nok")
        do {
            _ = try await Scenario([.transfer(literal, "8.8.8.8:443", oversizedHeaders)]).fetch(literal)
            throw Failure("Response headers evaded byte cap")
        } catch FetchGateError.size { }
        let head = Data(repeating: 65, count: FetchGate.maxBytes)
        try require(try await bodyText(head) == String(decoding: head, as: UTF8.self), "Exact cap marked truncated")
        let partial = head.dropLast(2) + Data("☃".utf8)
        let result = try await bodyText(partial)
        try require(result == String(decoding: head.dropLast(2), as: UTF8.self) + "\n[Fetch truncated at 64 KiB]", "Split UTF-8 scalar")
        for invalid in [Data([65, 0, 66]), Data([65, 0xff]) + head, head.dropLast(2) + Data([0xe0, 0x80, 0x80])] {
            do {
                _ = try await bodyText(invalid)
                throw Failure("Returned invalid UTF-8 or control text")
            } catch FetchGateError.encoding { }
        }
        print("fetch gate: bound peers, redirects, deadlines, cancellation and UTF-8 limits")
    }
}