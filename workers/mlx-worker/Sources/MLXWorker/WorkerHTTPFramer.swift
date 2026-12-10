import Foundation

// One reader per connection, mutated only on the server's serial receive queue.
final class WorkerHTTPFramer: @unchecked Sendable {
    static let headerLimit = 64 * 1024
    static let bodyLimit = 8 * 1024 * 1024
    private static let headerEnd = Data("\r\n\r\n".utf8)

    enum Rejection: Int, Error {
        case malformed = 400, bodyTooLarge = 413, headersTooLarge = 431

        var message: String {
            switch self {
            case .malformed: "Malformed HTTP request"
            case .bodyTooLarge: "Request body too large"
            case .headersTooLarge: "Headers too large"
            }
        }
    }

    struct Head: Sendable {
        let method: String, path: String, headers: [String: String], contentLength: Int

        fileprivate init(_ raw: Data) throws(Rejection) {
            let lines = String(decoding: raw, as: UTF8.self).split(separator: "\r\n", omittingEmptySubsequences: false)
            guard let first = lines.first else { throw .malformed }
            let parts = first.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 3, !parts[0].isEmpty, parts[0].utf8.allSatisfy(Self.isTokenByte),
                  parts[1].hasPrefix("/"), parts[1].utf8.allSatisfy({ (33...126).contains($0) }),
                  parts[2] == "HTTP/1.1" || parts[2] == "HTTP/1.0" else { throw .malformed }
            method = String(parts[0]); path = String(parts[1])
            var fields = [String: String]()
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                      line[..<colon].utf8.allSatisfy(Self.isTokenByte) else { throw .malformed }
                let name = line[..<colon].lowercased(), value = line[line.index(after: colon)...]
                guard fields[name] == nil, value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw .malformed }
                fields[name] = value.trimmingCharacters(in: .whitespaces)
            }
            guard fields["transfer-encoding"] == nil, fields["expect"] == nil,
                  fields["trailer"] == nil, fields["upgrade"] == nil else { throw .malformed }
            let size = fields["content-length"] ?? "0"
            guard !size.isEmpty, size.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(size) else { throw .malformed }
            guard length <= WorkerHTTPFramer.bodyLimit else { throw .bodyTooLarge }
            headers = fields; contentLength = length
        }

        private static func isTokenByte(_ byte: UInt8) -> Bool {
            switch byte {
            case 48...57, 65...90, 97...122, 33, 35...39, 42...43, 45...46, 94...96, 124, 126: true
            default: false
            }
        }
    }

    private var bytes = Data()
    private var parsedHead: Head?

    // The caller stops reading after a complete request or a rejection.
    func append(_ chunk: Data) throws(Rejection) -> (head: Head, body: Data)? {
        let head: Head, remaining: Data
        if let parsedHead {
            head = parsedHead
            remaining = chunk
        } else {
            let previousCount = bytes.count
            let prefix = chunk.prefix(Self.headerLimit - previousCount)
            appendBytes(prefix)
            // Only the last three old bytes can start a delimiter completed by this read.
            let from = bytes.startIndex + max(0, previousCount - (Self.headerEnd.count - 1))
            guard let end = bytes.range(of: Self.headerEnd, in: from..<bytes.endIndex) else {
                guard bytes.count < Self.headerLimit else { throw .headersTooLarge }
                return nil
            }
            head = try Head(bytes[..<end.lowerBound])
            parsedHead = head
            bytes = bytes[end.upperBound...]
            remaining = chunk.dropFirst(prefix.count)
        }
        guard bytes.count <= head.contentLength, remaining.count <= head.contentLength - bytes.count else { throw .malformed }
        appendBytes(remaining)
        return bytes.count == head.contentLength ? (head, bytes) : nil
    }

    private func appendBytes(_ data: Data) {
        if data.isEmpty { return }
        if bytes.isEmpty { bytes = data } else { bytes.append(data) }
    }
}
