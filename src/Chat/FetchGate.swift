import Darwin
import Foundation

enum FetchGateError: LocalizedError {
    case length, scheme, secrets, address(String), response(Int), size, encoding, timeout, transport(String)

    var errorDescription: String? {
        switch self {
        case .length: return "URL too long."
        case .scheme: return "Only https URLs can be fetched."
        case .secrets: return "URLs with embedded credentials or fragments are not allowed."
        case .address(let host): return "Fetching \(host) is not allowed (private, local or unresolved address)."
        case .response(let code): return "The server answered \(code)."
        case .size: return "The response headers exceeded the fetch size limit."
        case .encoding: return "The page is not clean UTF-8 text."
        case .timeout: return "The fetch timed out."
        case .transport(let detail): return detail
        }
    }
}

enum FetchGate {
    static let maxBytes = 64 * 1024
    static let requestTimeout: TimeInterval = 12

    static func syntaxOnly(_ text: String) throws -> URLComponents {
        guard text.utf8.count <= 2048 else { throw FetchGateError.length }
        guard let url = URLComponents(string: text), url.scheme?.lowercased() == "https",
              let authority = url.url?.host?.lowercased(), !authority.isEmpty else { throw FetchGateError.scheme }
        guard url.user == nil, url.password == nil, url.fragment == nil else { throw FetchGateError.secrets }
        let host = authority.contains(":") && !authority.hasPrefix("[") ? "[\(authority)]" : authority
        if host.hasPrefix("[") && host.hasSuffix("]") {
            var ip = in6_addr()
            guard inet_pton(AF_INET6, String(host.dropFirst().dropLast()), &ip) == 1 else { throw FetchGateError.scheme }
        } else {
            guard host.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46 }),
                  !host.hasPrefix("-"), !host.hasPrefix(".") else { throw FetchGateError.scheme }
        }
        if let port = url.port, !(1...65535).contains(port) { throw FetchGateError.scheme }
        // Rebuild the authority from validated components, not user-encoded delimiters.
        var clean = URLComponents()
        clean.scheme = "https"
        clean.host = host
        clean.port = url.port
        clean.percentEncodedPath = url.percentEncodedPath
        clean.percentEncodedQuery = url.percentEncodedQuery
        guard clean.url != nil else { throw FetchGateError.scheme }
        return clean
    }

    /// Canonical numeric address or nil. In particular, never pass a name, zone ID,
    /// IPv4-mapped IPv6 address or translation/tunnel prefix to the transport.
    static func publicPeer(_ text: String) -> String? {
        guard !text.utf8.contains(0) else { return nil }
        var v4 = in_addr()
        if inet_pton(AF_INET, text, &v4) == 1 {
            let n = UInt32(bigEndian: v4.s_addr)
            let a = n >> 24, ab = n >> 16, abc = n >> 8
            guard a != 0, a != 10, a != 127, a < 224,
                  !(0x6440...0x647f).contains(ab), ab != 0xa9fe,
                  !(0xac10...0xac1f).contains(ab), ab != 0xc0a8,
                  abc != 0xc00000, abc != 0xc00002, abc != 0xc05863,
                  !(0xc612...0xc613).contains(ab), abc != 0xc63364, abc != 0xcb0071 else { return nil }
            return text   // inet_pton accepts only dotted decimal
        }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, text, &v6) == 1 else { return nil }
        let allowed = withUnsafeBytes(of: v6) { b in
            b[0] >> 5 == 1 && !(b[0] == 0x20 && b[1] == 1 && (b[2] < 2 || (b[2] == 0xd && b[3] == 0xb8))) &&
                !(b[0] == 0x20 && b[1] == 2) && !(b[0] == 0x3f && b[1] == 0xff && b[2] < 0x10)
        }
        guard allowed else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &v6, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return "[\(String(cString: buffer))]"
    }

    struct Command {
        let path: String
        let arguments: [String]

        func process() -> Process {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = arguments
            return p
        }
    }

    static func fetch(_ text: String) async throws -> String {
        try await fetch(text, timeout: requestTimeout, process: { $0.process() })
    }

    static func fetch(_ text: String, timeout: TimeInterval, now: @escaping @Sendable () -> DispatchTime = { .now() },
                      process: @escaping @Sendable (Command) throws -> Process) async throws -> String {
        let job = FetchJob(timeout: timeout, now: now, process: process)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try fetch(text, job: job) })
                }
            }
        } onCancel: {
            job.cancel()
        }
    }

    private static func fetch(_ text: String, job: FetchJob) throws -> String {
        var next = text
        for hop in 0...8 {
            try job.check()
            let parts = try syntaxOnly(next)
            guard let url = parts.url, let host = parts.host else { throw FetchGateError.scheme }
            let peer = try resolve(host, job: job)
            // Only the connection endpoint changes. curl still uses the URL's host
            // for TLS SNI, certificate verification and the HTTP Host header. A
            // wildcard match means a host spelling difference cannot unpin it.
            let curl = Command(path: "/usr/bin/curl", arguments: [
                "--disable", "--silent", "--globoff", "--proto", "=https", "--proxy", "", "--noproxy", "*",
                "--http1.1", "--include", "--no-buffer", "--connect-to", "::\(peer):\(parts.port ?? 443)", "--url", url.absoluteString
            ])
            var response = FetchResponse()
            try job.run(curl) { try response.receive($0) }
            try job.check()
            if let location = response.location {
                guard hop < 8, let target = URL(string: location, relativeTo: url)?.absoluteURL else {
                    throw FetchGateError.transport("Invalid or excessive fetch redirects.")
                }
                next = target.absoluteString
            } else {
                let result = try response.text()
                try job.check()
                return result
            }
        }
        throw FetchGateError.transport("Too many redirects.")
    }

    private static func resolve(_ host: String, job: FetchJob) throws -> String {
        if host.contains(":") || host.utf8.allSatisfy({ (48...57).contains($0) || $0 == 46 }) {
            let literal = host.hasPrefix("[") ? String(host.dropFirst().dropLast()) : host
            guard let peer = publicPeer(literal) else { throw FetchGateError.address(host) }
            return peer
        }
        // The system host lookup runs in a cancellable child, not a detached
        // getaddrinfo thread that can outlive the fetch's deadline.
        var records = Data()
        try job.run(Command(path: "/usr/bin/dscacheutil", arguments: ["-q", "host", "-a", "name", host])) {
            guard records.count + $0.count <= maxBytes else { throw FetchGateError.address(host) }
            records.append(contentsOf: $0)
            return true
        }
        guard let listing = String(data: records, encoding: .utf8) else { throw FetchGateError.address(host) }
        var chosen: String?
        for line in listing.split(whereSeparator: \.isNewline) {
            let fields = line.split(whereSeparator: \.isWhitespace)
            guard fields.first == "ip_address:" || fields.first == "ipv6_address:" else { continue }
            guard fields.count >= 2 else { throw FetchGateError.address(host) }
            for field in fields.dropFirst() {
                guard let peer = publicPeer(String(field)) else { throw FetchGateError.address(host) }
                if chosen == nil || (chosen?.first == "[" && peer.first != "[") { chosen = peer }
            }
        }
        guard let chosen else { throw FetchGateError.address(host) }
        return chosen
    }
}

/// A single monotonic deadline and cancellation wakeup cover resolution,
/// redirects, TLS, headers and body, including a child that stops writing.
private final class FetchJob: @unchecked Sendable {
    private let deadline: DispatchTime
    private let now: @Sendable () -> DispatchTime
    private let wakeup = Pipe()
    private let process: @Sendable (FetchGate.Command) throws -> Process

    init(timeout: TimeInterval, now: @escaping @Sendable () -> DispatchTime,
         process: @escaping @Sendable (FetchGate.Command) throws -> Process) {
        self.now = now
        deadline = now() + timeout
        self.process = process
    }

    func cancel() { try? wakeup.fileHandleForWriting.write(contentsOf: Data([1])) }

    func check() throws {
        var signal = pollfd(fd: wakeup.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
        if poll(&signal, 1, 0) > 0 { throw CancellationError() }
        if now() >= deadline { throw FetchGateError.timeout }
    }

    func run(_ command: FetchGate.Command, receive: (UnsafeRawBufferPointer) throws -> Bool) throws {
        try check()
        let child = try process(command), output = Pipe()
        child.environment = [:]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        let fd = output.fileHandleForReading.fileDescriptor
        var descriptors = [
            pollfd(fd: wakeup.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0),
            pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        ]
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            try check()
            let now = self.now().uptimeNanoseconds
            guard now < deadline.uptimeNanoseconds else { throw FetchGateError.timeout }
            let remaining = Int32(clamping: (deadline.uptimeNanoseconds - now + 999_999) / 1_000_000)
            let eof = descriptors[1].fd < 0
            if eof && !child.isRunning { break }
            // Normally EOF and process exit coincide. Still bound the wait for a
            // child that closes stdout before exiting; don't block in waitUntilExit.
            let ready = poll(&descriptors, 2, eof ? min(remaining, 5) : remaining)
            if ready < 0 && errno == EINTR { continue }
            guard ready >= 0 else { throw FetchGateError.transport("The fetch pipe failed.") }
            if descriptors[0].revents != 0 { throw CancellationError() }
            if descriptors[1].revents == 0 { continue }
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw FetchGateError.transport("The fetch pipe failed.") }
            if n == 0 { descriptors[1].fd = -1; continue }
            let more = try buffer.withUnsafeBytes { try receive(UnsafeRawBufferPointer(rebasing: $0.prefix(n))) }
            if !more { try check(); return }
        }
        guard child.terminationStatus == 0 else { throw FetchGateError.transport("The secure fetch failed.") }
    }
}

private struct FetchResponse {
    private static let separator = Data([13, 10, 13, 10])
    private var headers = Data()
    private var headerCount = 0
    private var gotStatus = false
    private var body = Data()
    private var truncated = false
    private(set) var location: String?

    mutating func receive(_ bytes: UnsafeRawBufferPointer) throws -> Bool {
        if gotStatus { return appendBody(bytes) }
        var search = max(headers.startIndex, headers.endIndex - 3)
        headers.append(contentsOf: bytes)
        while let end = headers.range(of: Self.separator, in: search..<headers.endIndex) {
            headerCount += end.upperBound - headers.startIndex
            guard headerCount <= FetchGate.maxBytes else { throw FetchGateError.size }
            let lines = String(decoding: headers[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let status = lines[0].split(separator: " ", maxSplits: 2)
            guard status.count >= 2, status[0].hasPrefix("HTTP/1."), let code = Int(status[1]) else {
                throw FetchGateError.transport("Invalid fetch response.")
            }
            headers.removeSubrange(headers.startIndex..<end.upperBound)
            if (100..<200).contains(code) && code != 101 { search = headers.startIndex; continue }
            if [301, 302, 303, 307, 308].contains(code) {
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":"), line[..<colon].lowercased() == "location" else { continue }
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    guard location == nil, !value.isEmpty, value.utf8.count <= 2048 else { throw FetchGateError.response(code) }
                    location = value
                }
                guard location != nil else { throw FetchGateError.response(code) }
                return false
            }
            guard (200..<300).contains(code) else { throw FetchGateError.response(code) }
            gotStatus = true
            body = headers
            headers = Data()
            return true // the first read is smaller than the body cap
        }
        guard headerCount + headers.count <= FetchGate.maxBytes else { throw FetchGateError.size }
        return true
    }

    private mutating func appendBody(_ bytes: UnsafeRawBufferPointer) -> Bool {
        let room = FetchGate.maxBytes - body.count
        body.append(contentsOf: bytes.prefix(room))
        truncated = bytes.count > room
        return !truncated
    }

    func text() throws -> String {
        guard gotStatus, !body.isEmpty else { throw FetchGateError.encoding }
        var end = body.endIndex
        if truncated {
            // Drop only an incomplete, otherwise well-formed final scalar. Never
            // erase malformed bytes in the middle while looking for a valid head.
            var lead = end - 1
            while lead > body.startIndex && end - lead < 4 && body[lead] & 0xc0 == 0x80 { lead -= 1 }
            let b = body[lead]
            let width = (0xc2...0xdf).contains(b) ? 2 : (0xe0...0xef).contains(b) ? 3 : (0xf0...0xf4).contains(b) ? 4 : 0
            if end - lead < width {
                if end - lead > 1 {
                    let second = body[lead + 1]
                    guard !(b == 0xe0 && second < 0xa0 || b == 0xed && second >= 0xa0 ||
                            b == 0xf0 && second < 0x90 || b == 0xf4 && second >= 0x90) else { throw FetchGateError.encoding }
                }
                end = lead
            }
        }
        guard let result = String(data: body[..<end], encoding: .utf8),
              !result.unicodeScalars.contains(where: {
                  let n = $0.value
                  return (n < 32 && n != 9 && n != 10 && n != 13) || (127...159).contains(n)
              }) else { throw FetchGateError.encoding }
        return truncated ? result + "\n[Fetch truncated at \(FetchGate.maxBytes / 1024) KiB]" : result
    }
}