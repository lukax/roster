import Foundation

// Standalone: compile alongside WorkerHTTPFramer.swift; no Network, model, or MLX dependencies.
@main struct WorkerHTTPFramingTests {
    static func frame(_ chunks: [Data]) throws -> (head: WorkerHTTPFramer.Head, body: Data)? {
        let reader = WorkerHTTPFramer()
        for (index, chunk) in chunks.enumerated() {
            if let request = try reader.append(chunk) {
                precondition(index == chunks.count - 1, "Dispatched before receiving the full request")
                return request
            }
        }
        return nil
    }

    static func rejects(_ chunks: [Data], _ expected: WorkerHTTPFramer.Rejection) throws {
        do { _ = try frame(chunks) }
        catch let rejection as WorkerHTTPFramer.Rejection {
            precondition(rejection == expected, "Expected \(expected), got \(rejection)")
            return
        }
        preconditionFailure("Expected \(expected)")
    }

    static func postHead(_ headers: String) -> Data {
        Data("POST /v1/messages HTTP/1.1\r\n\(headers)\r\n\r\n".utf8)
    }

    static func main() throws {
        if CommandLine.arguments.dropFirst().first == "--bench" { try benchmark(); return }

        let body = Data("{\"text\":\"🙂\"}".utf8)
        let wire = postHead("cOnTenT-Length:\t\(body.count) \r\nX-Roster-Idle-Token: keep") + body
        func check(_ chunks: [Data]) throws {
            let request = try frame(chunks)
            precondition(request?.head.path == "/v1/messages" && request?.head.method == "POST")
            precondition(request?.head.headers["x-roster-idle-token"] == "keep" && request?.body == body)
        }
        // Non-zero Data indices, every delimiter split, and UTF-8 split mid-character.
        let slice = (Data(repeating: 0, count: 64) + wire).dropFirst(64)
        for offset in 1..<slice.count { try check([slice.prefix(offset), slice.dropFirst(offset)]) }
        try check(slice.indices.map { slice[$0...$0] })
        let incomplete = try frame([wire.dropLast()]); precondition(incomplete == nil)
        let health = try frame([Data("GET /health HTTP/1.1\r\n\r\n".utf8)])
        precondition(health?.head.path == "/health" && health?.body.isEmpty == true)

        for value in ["", " ", "-1", "+4", "3.0", "1, 1", "1 2", "12x", String(repeating: "9", count: 24)] {
            try rejects([postHead("Content-Length: \(value)")], .malformed)
        }
        for fields in ["Content-Length: 1\r\ncontent-length: 2", "Content-Length : 1", "Transfer-Encoding: chunked"] {
            try rejects([postHead(fields)], .malformed)
        }
        try rejects([postHead("Content-Length: 1") + Data([1, 2])], .malformed)
        try rejects([postHead("Content-Length: 1"), Data([1, 2])], .malformed)
        try rejects([postHead("Content-Length: \(WorkerHTTPFramer.bodyLimit + 1)")], .bodyTooLarge)
        let atBodyLimit = try frame([postHead("Content-Length: \(WorkerHTTPFramer.bodyLimit)")]); precondition(atBodyLimit == nil)

        let head = postHead("Content-Length: 1\r\nX-Padding: ")
        let padding = Data(repeating: 65, count: WorkerHTTPFramer.headerLimit - head.count)
        let padded = head.dropLast(4) + padding + head.suffix(4)
        let atHeaderLimit = try frame([padded.dropLast(2), padded.suffix(2) + Data([42])])
        precondition(atHeaderLimit?.body == Data([42]))
        try rejects([padded.dropLast(4) + Data([65]) + padded.suffix(4)], .headersTooLarge)
        try rejects([Data(repeating: 65, count: WorkerHTTPFramer.headerLimit)], .headersTooLarge)
        print("Worker HTTP framing tests passed")
    }

    // Compare body-size scaling at fixed fragmentation, and fragmentation at fixed body size.
    static func benchmark() throws {
        for size in [256 * 1024, 512 * 1024] {
            let head = postHead("Content-Length: \(size)")
            for width in [256, 4096] {
                let chunk = Data(repeating: 65, count: width)
                var parsed = 0
                let elapsed = try ContinuousClock().measure {
                    for _ in 0..<16 {
                        let reader = WorkerHTTPFramer()
                        _ = try reader.append(head)
                        for _ in 0..<(size / width) {
                            if let request = try reader.append(chunk) { parsed += request.body.count }
                        }
                    }
                }
                precondition(parsed == 16 * size)
                print("16 × \(size / 1024) KiB, \(width)-byte fragments: \(elapsed)")
            }
        }
    }
}
