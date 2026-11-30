import Foundation

// Confines model-driven URL fetching to public https endpoints. This gate is the
// single source of the network policy for the fetch_url tool: https-only, no
// credentials, no cookies, public addresses only, hard byte and time caps.
// Address classification is applied to every resolved address and again to any
// redirect target before it is followed.
enum FetchGateError: LocalizedError {
    case length, scheme, secrets, address(String), response(Int), size, encoding, transport(String)

    var errorDescription: String? {
        switch self {
        case .length: return "URL too long."
        case .scheme: return "Only https URLs can be fetched."
        case .secrets: return "URLs with embedded credentials or fragments are not allowed."
        case .address(let host): return "Fetching \(host) is not allowed (private or local address)."
        case .response(let code): return "The server answered \(code)."
        case .size: return "The page exceeded the fetch size limit."
        case .encoding: return "The page is not clean UTF-8 text."
        case .transport(let detail): return detail
        }
    }
}

enum FetchGate {
    static let maxBytes = 64 * 1024
    static let requestTimeout: TimeInterval = 12

    /// Full validation used by the fetch path: syntax, scheme, credentials and
    /// resolved-address classification.
    static func validate(_ text: String) throws -> URL {
        let components = try syntaxOnly(text)
        guard let host = components.host, Self.addressesArePublic(host) else {
            throw FetchGateError.address(components.host ?? text)
        }
        var clean = components
        clean.user = nil; clean.password = nil; clean.fragment = nil
        guard let url = clean.url, url.scheme?.lowercased() == "https" else { throw FetchGateError.scheme }
        return url
    }

    /// Syntax, scheme and credential policy without name resolution (hermetic;
    /// used by the contract test and shared by `validate`).
    static func syntaxOnly(_ text: String) throws -> URLComponents {
        guard text.utf8.count <= 2048 else { throw FetchGateError.length }
        guard let components = URLComponents(string: text),
              components.scheme?.lowercased() == "https",
              let host = components.host?.lowercased(), !host.isEmpty else { throw FetchGateError.scheme }
        guard components.user == nil, components.password == nil, components.fragment == nil else {
            throw FetchGateError.secrets
        }
        // Bare 'host:port' ambiguity would let a private port slip past the guard.
        guard !host.contains(":") || host.hasPrefix("[") else { throw FetchGateError.scheme }
        var clean = components
        clean.scheme = "https"
        clean.host = host
        return clean
    }

    /// Resolves `host` and requires every address to be public. Includes the
    /// metadata endpoint (169.254.169.254) in the denied link-local range.
    static func addressesArePublic(_ host: String) -> Bool {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &result) == 0, let list = result else { return false }
        defer { freeaddrinfo(list) }
        var found = false
        var cursor = Optional(list)
        while let entry = cursor {
            found = true
            if !addressIsPublic(entry.pointee.ai_addr.pointee) { return false }
            cursor = entry.pointee.ai_next
        }
        return found
    }

    private static func addressIsPublic(_ sa: sockaddr) -> Bool {
        switch Int32(sa.sa_family) {
        case AF_INET:
            // sockaddr_in: len(1) family(1) port(2) addr(4); sa_data starts at
            // byte 2, so the address is sa_data[2..6] in network order.
            let bytes = withUnsafeBytes(of: sa.sa_data) { Array($0) }
            guard bytes.count >= 6 else { return false }
            let ip = UInt32(bigEndian: Array(bytes[2..<6]).withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
            let a = UInt8((ip >> 24) & 0xFF), b = UInt8((ip >> 16) & 0xFF)
            if a == 0 || a == 10 || a == 127 || a == 255 { return false }       // 0/8, 10/8, 127/8, broadcast
            if a == 100 && (64...127).contains(b) { return false }              // CGNAT 100.64/10
            if a == 169 && b == 254 { return false }                            // link-local incl. metadata
            if a == 172 && (16...31).contains(b) { return false }               // 172.16/12
            if a == 192 && b == 168 { return false }                            // 192.168/16
            return a < 224                                                      // also deny 224/4+ multicast/reserved
        case AF_INET6:
            // sockaddr_in6: family(2) port(2) flowinfo(4) addr(16); sa_data holds
            // bytes 2..16, so the address starts at sa_data[6]. The first bytes
            // decide every denial class.
            let data = withUnsafeBytes(of: sa.sa_data) { Array($0) }
            guard data.count >= 14 else { return false }
            let b = Array(data[6..<14])
            if b.allSatisfy({ $0 == 0 }) { return false }                       // :: and ::1 prefixes
            if b[0] & 0xFE == 0xFC { return false }                             // fc00::/7 ULA
            if b[0] == 0xFE && (b[1] & 0xC0) == 0x80 { return false }           // fe80::/10 link-local
            if b[0] == 0xFF { return false }                                    // ff00::/8 multicast
            return true
        default:
            return false
        }
    }

    /// Fetches the bounded UTF-8 text of a public https URL.
    static func fetch(_ text: String) async throws -> String {
        let url = try validate(text)
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        config.timeoutIntervalForRequest = requestTimeout
        let session = URLSession(configuration: config, delegate: RedirectGate(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw FetchGateError.transport("The server did not answer over HTTP.") }
        guard (200..<300).contains(http.statusCode) else { throw FetchGateError.response(http.statusCode) }
        var collected = Data()
        var truncated = false
        for try await chunk in bytes {
            collected.append(chunk)
            if collected.count > maxBytes {
                collected = collected.prefix(maxBytes)
                truncated = true
                break
            }
        }
        if truncated {
            // Cut back to the last valid UTF-8 boundary (a truncated page may
            // split a multi-byte character), then return the bounded head.
            while !collected.isEmpty && String(data: collected, encoding: .utf8) == nil {
                _ = collected.popLast()
            }
        }
        guard collected.count > 0, let text = String(data: collected, encoding: .utf8),
              !text.unicodeScalars.contains(where: {
                  $0.value != 9 && $0.value != 10 && $0.value != 13 && ($0.value < 32 || (127...159).contains($0.value))
              }) else { throw FetchGateError.encoding }
        return truncated ? text + "\n[Fetch truncated at \(maxBytes / 1024) KiB]" : text
    }
}

// Every redirect target is re-validated; denied hosts cancel the redirect.
private final class RedirectGate: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let target = request.url?.absoluteString, let _ = try? FetchGate.validate(target) {
            completionHandler(request)
        } else {
            completionHandler(nil)
        }
    }
}