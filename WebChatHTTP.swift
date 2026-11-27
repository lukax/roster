import Foundation
import Network

// A one-request-per-connection HTTP/1.1 endpoint. Only the session handler
// knows which bearer is live; the listener never puts it in a URL or log.
@MainActor
final class WebChatHTTP {
    private let handler: @MainActor (String, String, String, Data) -> (Int, Data)
    private var listener: NWListener?
    private var port: UInt16?
    private var waiters = [CheckedContinuation<UInt16, Error>]()
    private var clients = [ObjectIdentifier: Client]()

    private static let page = Bundle.main.url(forResource: "WebChat", withExtension: "html").flatMap { try? Data(contentsOf: $0) }
    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let headerLimit = 16 * 1024

    init(handler: @escaping @MainActor (String, String, String, Data) -> (Int, Data)) { self.handler = handler }

    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { waiter in
            if let port { waiter.resume(returning: port); return }
            waiters.append(waiter)
            guard listener == nil else { return }
            do {
                let parameters = NWParameters.tcp
                parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
                let candidate = try NWListener(using: parameters)
                listener = candidate
                // All Network callbacks run on the queue passed to start().
                candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                    MainActor.assumeIsolated {
                        guard let self, let candidate, self.listener === candidate else { return }
                        switch state {
                        case .ready:
                            guard let port = candidate.port?.rawValue, port != 0 else { self.end(URLError(.cannotConnectToHost)); return }
                            self.port = port
                            for waiter in self.waiters { waiter.resume(returning: port) }
                            self.waiters.removeAll()
                        case .failed(let error), .waiting(let error): self.end(error)
                        case .cancelled: self.stop()
                        default: break
                        }
                    }
                }
                candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                    MainActor.assumeIsolated {
                        guard let self, let candidate, self.listener === candidate, self.clients.count < 32 else { connection.cancel(); return }
                        let client = Client(connection)
                        self.clients[ObjectIdentifier(client)] = client
                        client.deadline = Task { [weak self, weak client] in
                            do { try await Task.sleep(for: .seconds(10)) } catch { return }
                            if let client { self?.close(client) }
                        }
                        connection.start(queue: .main)
                        self.receive(client)
                    }
                }
                candidate.start(queue: .main)
            } catch { end(error) }
        }
    }

    func stop() { end(CancellationError()) }

    private func end(_ error: Error) {
        listener?.cancel()
        listener = nil
        port = nil
        clients.removeAll()
        for waiter in waiters { waiter.resume(throwing: error) }
        waiters.removeAll()
    }

    deinit { listener?.cancel() }

    @MainActor
    private final class Client {
        let connection: NWConnection
        var bytes = Data()
        var request: Request?
        var deadline: Task<Void, Never>?

        init(_ connection: NWConnection) { self.connection = connection }
        deinit { deadline?.cancel(); connection.cancel() }
    }

    private func close(_ client: Client) { clients.removeValue(forKey: ObjectIdentifier(client)) }

    private func receive(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: Self.headerLimit) { [weak self, weak client] data, _, eof, error in
            MainActor.assumeIsolated {
                guard let self, let client else { return }
                guard error == nil, let port = self.port else { self.close(client); return }
                do {
                    let previousEnd = client.bytes.endIndex
                    if let data {
                        if client.bytes.isEmpty { client.bytes = data } else { client.bytes.append(data) }
                    }
                    if client.request == nil {
                        // Include only the delimiter overlap from earlier reads, even for a slow sender.
                        let from = max(client.bytes.startIndex, previousEnd - (Self.headerEnd.count - 1))
                        if let end = client.bytes.range(of: Self.headerEnd, in: from..<client.bytes.endIndex) {
                            guard end.upperBound - client.bytes.startIndex <= Self.headerLimit else { throw Rejection(431) }
                            client.request = try Request(client.bytes[..<end.lowerBound], port: port)
                            client.bytes = client.bytes[end.upperBound...]
                        } else if client.bytes.count >= Self.headerLimit { throw Rejection(431) }
                    }
                    if let request = client.request {
                        guard client.bytes.count <= request.length else { throw Rejection(400) }
                        if client.bytes.count == request.length {
                            self.dispatch(request, body: client.bytes, to: client)
                            return
                        }
                    }
                    guard !eof, data?.isEmpty == false else { throw Rejection(400) }
                    self.receive(client)
                } catch let rejection as Rejection {
                    self.reply(to: client, status: rejection.status, allow: rejection.allow)
                } catch { self.reply(to: client, status: 400) }
            }
        }
    }

    private struct Rejection: Error {
        let status: Int
        let allow: String?
        init(_ status: Int, allow: String? = nil) { self.status = status; self.allow = allow }
    }

    private struct Request {
        let method: String, target: String, token: String
        let length: Int

        init(_ raw: Data, port: UInt16) throws {
            guard raw.allSatisfy({ (32...126).contains($0) || $0 == 9 || $0 == 13 || $0 == 10 }) else { throw Rejection(400) }
            let lines = String(decoding: raw, as: UTF8.self).split(separator: "\r\n", omittingEmptySubsequences: false)
            guard let first = lines.first else { throw Rejection(400) }
            let words = first.split(separator: " ", omittingEmptySubsequences: false)
            guard words.count == 3, words[2] == "HTTP/1.1", !words[0].isEmpty, words[0].utf8.allSatisfy(Self.isTokenByte),
                  words[1].hasPrefix("/"), !words[1].hasPrefix("//"), !words[1].contains("#"),
                  words[1].utf8.allSatisfy({ (33...126).contains($0) }) else { throw Rejection(400) }
            method = String(words[0]); target = String(words[1])

            var fields = [String: String]()
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                      line[..<colon].utf8.allSatisfy(Self.isTokenByte) else { throw Rejection(400) }
                let name = line[..<colon].lowercased(), value = line[line.index(after: colon)...]
                guard fields[name] == nil, value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { throw Rejection(400) }
                fields[name] = value.trimmingCharacters(in: .whitespaces)
            }

            let host = "127.0.0.1:\(port)"
            guard fields["host"] == host else { throw Rejection(403) }
            guard fields["transfer-encoding"] == nil, fields["trailer"] == nil, fields["expect"] == nil,
                  fields["upgrade"] == nil, fields["content-encoding"] == nil else { throw Rejection(400) }
            if let size = fields["content-length"] {
                guard !size.isEmpty, size.utf8.allSatisfy({ (48...57).contains($0) }), let n = Int(size) else { throw Rejection(400) }
                guard n <= 256 * 1024 else { throw Rejection(413) }
                length = n
            } else { length = 0 }

            let verb: String
            switch target {
            case "/", "/state": verb = "GET"
            case "/send", "/stop": verb = "POST"
            default:
                let prefix = "/state?since="
                guard target.hasPrefix(prefix) else { throw Rejection(404) }
                let since = target.dropFirst(prefix.count)
                guard !since.isEmpty, !since.contains("&"), since.removingPercentEncoding != nil else { throw Rejection(400) }
                verb = "GET"
            }
            guard method == verb else { throw Rejection(405, allow: verb) }
            guard method != "GET" || length == 0 else { throw Rejection(400) }
            if target == "/" { token = ""; return }

            let origin = "http://\(host)"
            if let supplied = fields["origin"], supplied != origin { throw Rejection(403) }
            if let site = fields["sec-fetch-site"], site != "same-origin" && site != "none" { throw Rejection(403) }
            if method == "POST" {
                guard fields["origin"] == origin else { throw Rejection(403) }
                let mime = fields["content-type"]?.lowercased().split(separator: ";", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces) }
                guard mime == ["application/json"] || mime == ["application/json", "charset=utf-8"] else { throw Rejection(415) }
                guard fields["content-length"] != nil, length > 0 else { throw Rejection(400) }
            }
            guard let auth = fields["authorization"], auth.prefix(7).lowercased() == "bearer " else { throw Rejection(401) }
            let credential = auth.dropFirst(7)
            guard !credential.isEmpty, credential.utf8.allSatisfy({ Self.isTokenByte($0) || $0 == 47 || $0 == 61 }) else { throw Rejection(401) }
            token = String(credential)
        }

        private static func isTokenByte(_ byte: UInt8) -> Bool {
            switch byte {
            case 48...57, 65...90, 97...122, 33, 35...39, 42...43, 45...46, 94...96, 124, 126: true
            default: false
            }
        }
    }

    private func dispatch(_ request: Request, body: Data, to client: Client) {
        if request.target == "/" {
            guard let page = Self.page else { reply(to: client, status: 500); return }
            reply(to: client, status: 200, body: page, type: "text/html; charset=utf-8")
        } else {
            let (status, data) = handler(request.method, request.target, request.token, body)
            reply(to: client, status: status, body: data, type: status == 200 ? "application/json" : "text/plain; charset=utf-8")
        }
    }

    private func reply(to client: Client, status: Int, body: Data? = nil, type: String = "text/plain; charset=utf-8", allow: String? = nil) {
        let reason: String = switch status {
        case 200: "OK"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 409: "Conflict"
        case 410: "Gone"
        case 413: "Content Too Large"
        case 415: "Unsupported Media Type"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        default: "Request Failed"
        }
        let payload = status == 204 ? Data() : body ?? Data(reason.utf8)
        var headers = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nCross-Origin-Resource-Policy: same-origin\r\nContent-Security-Policy: default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\n"
        if status != 204 { headers += "Content-Type: \(type)\r\nContent-Length: \(payload.count)\r\n" }
        if let allow { headers += "Allow: \(allow)\r\n" }
        if status == 401 { headers += "WWW-Authenticate: Bearer\r\n" }
        headers += "\r\n"

        let done = NWConnection.SendCompletion.contentProcessed { [weak self, weak client] _ in
            MainActor.assumeIsolated { if let client { self?.close(client) } }
        }
        let head = Data(headers.utf8)
        // Don't copy a potentially large conversation snapshot just to prepend headers.
        client.connection.send(content: head, contentContext: .finalMessage, isComplete: payload.isEmpty, completion: payload.isEmpty ? done : .idempotent)
        if !payload.isEmpty { client.connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: done) }
    }
}
