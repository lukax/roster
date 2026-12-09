import Foundation
import Network

// Loopback-only OpenAI-compatible router on a single stable port.
// The public model ID identifies an installation. The upstream ID and slot size
// come from /v1/models and are valid only for this particular verified worker.
@MainActor
final class LocalModelRouter: ObservableObject {
    static let shared = LocalModelRouter()
    nonisolated static let enabledKey = "unifiedRouterEnabled"
    nonisolated static let portKey = "unifiedRouterPort"
    nonisolated static let defaultPort: UInt16 = 11435

    struct Installed: Equatable {
        let id: String
        let name: String
        let context: Int
        var status: String = "stopped"
    }

    struct Worker: Hashable, Sendable {
        let id: String
        let port: Int
        let pid: Int
    }

    struct Route: Equatable, Sendable {
        let worker: Worker
        let alias: String
        let originalName: String
        var id: String { worker.id }
        let reasoningBudget: ReasoningBudget
        var sleeping = false

        func matchesName(_ name: String) -> Bool {
            alias.caseInsensitiveCompare(name) == .orderedSame ||
            originalName.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    struct ModelInfo {
        let wireID: String
        let context: Int?
        let advertised: [String: Any]

        init?(data: Data, id: String) {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["data"] as? [[String: Any]], rows.count == 1,
                  var row = rows.first, let wire = row["id"] as? String,
                  !wire.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  wire.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            wireID = wire
            // b12977 reports slot_n_ctx here, not total or trained context.
            let n = (row["meta"] as? [String: Any])?["n_ctx"] as? Int
            context = n.flatMap { (2...Int(Int32.max)).contains($0) ? $0 : nil }
            row["id"] = id
            advertised = row
        }

        func forwarding(_ payload: [String: Any], budget: ReasoningBudget) -> [String: Any] {
            var body = payload
            body["model"] = wireID
            LocalModelRouter.applyThinkingHeadroom(&body, budget: budget)
            return body
        }
    }

    @Published private(set) var running = false
    @Published private(set) var port: UInt16 = defaultPort
    @Published private(set) var lastError: String? = nil
    @Published private(set) var routedRequests = 0

    private var routes: [Route] = []
    @Published private var installed: [String: Installed] = [:]
    private var startInstalled: (@MainActor (String) async throws -> Void)?
    private let startupTimeout: Duration
    private var startups: [String: Startup] = [:]
    @Published private var metadata: [Worker: ModelInfo] = [:]
    private var probes: [Worker: Task<Void, Never>] = [:]
    private var probeQueue: [Worker] = []
    private var listener: NWListener?
    private var clients = [ObjectIdentifier: Client]()
    var hasActiveClients: Bool { !clients.isEmpty }

    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let headerLimit = 64 * 1024
    private static let bodyLimit = 8 * 1024 * 1024

    var baseURLString: String { "http://127.0.0.1:\(port)/v1" }

    init(startupTimeout: Duration = .seconds(180)) {
        self.startupTimeout = startupTimeout
    }

    func updateInstalled(_ models: [Installed], start: @escaping @MainActor (String) async throws -> Void) {
        startInstalled = start
        guard installed.count != models.count || models.contains(where: { installed[$0.id] != $0 }) else { return }
        installed = Dictionary(models.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in startups.keys where installed[id] == nil {
            finishStartup(id, with: .unavailable("Model is no longer installed"))
        }
    }

    func updateRoutes(_ latest: [Route]) {
        routes = latest
        let workers = Set(latest.map(\.worker))
        for (worker, probe) in probes where !workers.contains(worker) {
            probe.cancel()
            probes.removeValue(forKey: worker)
        }
        for worker in metadata.keys where !workers.contains(worker) { metadata.removeValue(forKey: worker) }
        probeQueue.removeAll { !workers.contains($0) }
        for client in clients.values {
            if let worker = client.worker, !workers.contains(worker) { close(client) }
        }
        // The server caches /v1/models even while sleeping. Never use /slots
        // for discovery: polling it can keep an otherwise idle model awake.
        for route in latest { enqueueProbe(route.worker) }
        startProbes()
    }

    private func enqueueProbe(_ worker: Worker) {
        if metadata[worker] == nil && probes[worker] == nil && !probeQueue.contains(worker) {
            probeQueue.append(worker)
        }
    }

    private func startProbes() {
        while probes.count < 4, let worker = probeQueue.popLast() {
            probes[worker] = Task { [weak self] in
                let session = LoopbackHTTP.session(timeout: 2)
                defer { session.invalidateAndCancel() }
                let url = URL(string: "http://127.0.0.1:\(worker.port)/v1/models")!
                let data = try? await LoopbackHTTP.data(from: url, session: session, limit: 128 * 1024)
                guard !Task.isCancelled, let self else { return }
                self.probes.removeValue(forKey: worker)
                if let data, let info = ModelInfo(data: data, id: worker.id) { self.metadata[worker] = info }
                self.startProbes()
            }
        }
    }

    func context(for worker: Worker) -> Int? { metadata[worker]?.context }

    func snippet(for worker: Worker, client: ClientSnippet) -> String? {
        guard let info = metadata[worker], let context = info.context else { return nil }
        return client.render(modelID: running ? worker.id : info.wireID,
                             baseURL: running ? baseURLString : "http://127.0.0.1:\(worker.port)/v1",
                             contextTokens: context)
    }

    // Both discovery surfaces use the same catalog. Planned slot sizes are for
    // client configuration only; a request still needs a verified wire ID.
    private func forEachListedModel(_ visit: (String, String, Int?, ModelInfo?, String) -> Void) {
        var listed = Set<String>()
        for route in routes {
            guard let info = metadata[route.worker], listed.insert(route.id).inserted else { continue }
            let model = installed[route.id]
            visit(route.id, model?.name ?? route.alias, info.context ?? model?.context, info, route.sleeping ? "sleep" : "ready")
        }
        for id in installed.keys.sorted() where !listed.contains(id) {
            if let model = installed[id] { visit(id, model.name, model.context, nil, model.status) }
        }
    }

    func openCodeProvider() -> [String: Any]? {
        guard running else { return nil }
        var models: [String: [String: Any]] = [:]
        forEachListedModel { id, name, context, _, _ in
            if let context { models[id] = ClientSnippet.openCodeModel(name: name, context: context) }
        }
        guard !models.isEmpty else { return nil }
        return ClientSnippet.openCodeProvider(baseURL: baseURLString, models: models)
    }

    func sync(enabled: Bool, port targetPort: UInt16 = defaultPort) {
        let clamped = targetPort >= 1024 ? targetPort : Self.defaultPort
        if !enabled {
            stop()
            port = clamped
            lastError = nil
            return
        }
        if port == clamped && listener != nil { return }
        stop()
        start(port: clamped)
    }

    private func start(port targetPort: UInt16) {
        guard targetPort >= 1024, let nwPort = NWEndpoint.Port(rawValue: targetPort) else {
            lastError = "Invalid router port."
            return
        }
        do {
            let params = NWParameters.tcp
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            let candidate = try NWListener(using: params)
            listener = candidate
            port = targetPort
            lastError = nil
            candidate.stateUpdateHandler = { [weak self, weak candidate] state in
                MainActor.assumeIsolated {
                    guard let self, let candidate, self.listener === candidate else { return }
                    switch state {
                    case .ready:
                        self.running = true
                        self.lastError = nil
                    case .failed(let error), .waiting(let error):
                        self.stop()
                        self.lastError = error.localizedDescription
                    case .cancelled:
                        self.running = false
                    default: break
                    }
                }
            }
            candidate.newConnectionHandler = { [weak self, weak candidate] connection in
                MainActor.assumeIsolated {
                    guard let self, let candidate, self.listener === candidate, self.clients.count < 16 else {
                        connection.cancel(); return
                    }
                    let client = Client(connection)
                    self.clients[ObjectIdentifier(client)] = client
                    self.setDeadline(client, seconds: 15)
                    connection.stateUpdateHandler = { [weak self, weak client] state in
                        MainActor.assumeIsolated {
                            if case .failed = state, let client { self?.close(client) }
                        }
                    }
                    connection.start(queue: .main)
                    self.receive(client)
                }
            }
            candidate.start(queue: .main)
        } catch {
            running = false
            lastError = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        for client in clients.values { close(client) }
        running = false
    }

    deinit { listener?.cancel() }

    @MainActor
    private final class Client {
        let connection: NWConnection
        var bytes = Data()
        var head: RequestHead?
        var task: Task<Void, Never>?
        var deadline: Task<Void, Never>?
        var worker: Worker?
        var pendingID: String?

        init(_ connection: NWConnection) { self.connection = connection }
        deinit { deadline?.cancel(); task?.cancel(); connection.cancel() }
    }

    private enum Readiness {
        case ready(Route, ModelInfo)
        case unavailable(String)
    }

    @MainActor
    private final class Startup {
        var waiters: [ObjectIdentifier: (Readiness) -> Void] = [:]
        var task: Task<Void, Never>?
        var deadline: Task<Void, Never>?

        func cancel() { task?.cancel(); deadline?.cancel() }
    }

    struct RequestHead {
        let method: String
        let path: String
        let contentLength: Int
    }

    private func close(_ client: Client) {
        clients.removeValue(forKey: ObjectIdentifier(client))
        if let id = client.pendingID, let startup = startups[id] {
            client.pendingID = nil
            startup.waiters.removeValue(forKey: ObjectIdentifier(client))
            if startup.waiters.isEmpty {
                startups.removeValue(forKey: id)
                startup.cancel()
            }
        }
        client.task?.cancel()
        client.deadline?.cancel()
        client.connection.cancel()
    }

    private func setDeadline(_ client: Client, seconds: Int) {
        client.deadline?.cancel()
        client.deadline = Task { [weak self, weak client] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            guard !Task.isCancelled else { return }
            if let client { self?.close(client) }
        }
    }

    private func receive(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self, weak client] data, _, eof, error in
            MainActor.assumeIsolated {
                guard let self, let client else { return }
                guard error == nil else { self.close(client); return }
                let previousEnd = client.bytes.endIndex
                if let data {
                    if client.bytes.isEmpty { client.bytes = data } else { client.bytes.append(data) }
                }
                if client.head == nil {
                    let from = max(client.bytes.startIndex, previousEnd - (Self.headerEnd.count - 1))
                    if let end = client.bytes.range(of: Self.headerEnd, in: from..<client.bytes.endIndex) {
                        guard end.upperBound - client.bytes.startIndex <= Self.headerLimit,
                              let parsed = Self.parseHead(client.bytes[..<end.lowerBound], port: self.port) else {
                            self.sendJSON(to: client, status: 400, object: ["error": ["message": "Malformed HTTP request"]])
                            return
                        }
                        guard parsed.contentLength <= Self.bodyLimit else {
                            self.sendJSON(to: client, status: 413, object: ["error": ["message": "Request body too large"]])
                            return
                        }
                        client.head = parsed
                        client.bytes = client.bytes[end.upperBound...]
                    } else if client.bytes.count >= Self.headerLimit {
                        self.sendJSON(to: client, status: 431, object: ["error": ["message": "Headers too large"]])
                        return
                    }
                }
                if let head = client.head {
                    guard client.bytes.count <= head.contentLength else {
                        self.sendJSON(to: client, status: 400, object: ["error": ["message": "Unexpected request bytes"]])
                        return
                    }
                    if client.bytes.count == head.contentLength {
                        let body = client.bytes
                        client.bytes = Data()
                        self.handle(head, body: body, client: client)
                        return
                    }
                }
                if eof || data?.isEmpty != false {
                    self.close(client)
                    return
                }
                self.receive(client)
            }
        }
    }

    nonisolated static func parseHead(_ raw: Data, port: UInt16) -> RequestHead? {
        guard raw.allSatisfy({ (32...126).contains($0) || $0 == 9 || $0 == 13 || $0 == 10 }) else { return nil }
        let lines = String(decoding: raw, as: UTF8.self).components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2] == "HTTP/1.1", ["GET", "POST"].contains(parts[0]),
              parts[1].hasPrefix("/"), !parts[1].hasPrefix("//"), !parts[1].contains("#"),
              parts[1].utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
        let method = String(parts[0]), path = String(parts[1])
        var fields: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":"), colon > line.startIndex,
                  line[..<colon].utf8.allSatisfy({ byte in
                      switch byte {
                      case 48...57, 65...90, 97...122, 33, 35...39, 42...43, 45...46, 94...96, 124, 126: return true
                      default: return false
                      }
                  }) else { return nil }
            let name = line[..<colon].lowercased(), value = line[line.index(after: colon)...]
            guard fields[name] == nil, value.utf8.allSatisfy({ $0 == 9 || (32...126).contains($0) }) else { return nil }
            fields[name] = value.trimmingCharacters(in: .whitespaces)
        }
        guard let host = fields["host"]?.lowercased(), host == "127.0.0.1:\(port)" || host == "localhost:\(port)",
              fields["origin"].map({ $0 == "http://\(host)" }) ?? true,
              fields["sec-fetch-site"].map({ ["none", "same-origin"].contains($0) }) ?? true,
              ["transfer-encoding", "expect", "upgrade", "trailer", "content-encoding"].allSatisfy({ fields[$0] == nil }) else { return nil }
        let size = fields["content-length"] ?? "0"
        guard !size.isEmpty, size.utf8.allSatisfy({ (48...57).contains($0) }), let length = Int(size) else { return nil }
        if method == "POST" {
            let type = fields["content-type"]?.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespaces).lowercased()
            guard type == "application/json", length > 0 else { return nil }
        } else if length != 0 { return nil }
        return RequestHead(method: method, path: path, contentLength: length)
    }

    private func handle(_ head: RequestHead, body: Data, client: Client) {
        if head.method == "GET" && head.path == "/health" {
            sendJSON(to: client, status: 200, object: ["status": "ok", "models": metadata.count])
            return
        }
        if head.method == "GET" && head.path == "/v1/models" {
            var rows: [[String: Any]] = []
            forEachListedModel { id, name, context, info, status in
                var row = info?.advertised ?? ["id": id, "object": "model", "owned_by": "roster"]
                row["roster_name"] = name
                row["roster_status"] = status
                if let context, info?.context == nil {
                    var meta = row["meta"] as? [String: Any] ?? [:]
                    meta["n_ctx"] = context
                    row["meta"] = meta
                }
                rows.append(row)
            }
            sendJSON(to: client, status: 200, object: ["object": "list", "data": rows])
            return
        }
        if head.method == "POST" && (head.path == "/v1/chat/completions" || head.path == "/v1/completions") {
            guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                sendJSON(to: client, status: 400, object: ["error": ["message": "Request body must be a JSON object"]])
                return
            }
            guard let requested = payload["model"] as? String, !requested.isEmpty else {
                sendJSON(to: client, status: 400, object: ["error": ["message": "A model ID is required"]])
                return
            }
            guard let id = modelID(for: requested) else {
                sendJSON(to: client, status: 404, object: ["error": ["message": "Unknown or ambiguous model. Use an ID from /v1/models."]])
                return
            }
            let matches = routes.lazy.filter { $0.id == id }.prefix(2)
            if matches.count > 1 {
                sendJSON(to: client, status: 503, object: ["error": ["message": "Multiple workers claim this model ID"]])
            } else if startups[id] == nil, let route = matches.first, let info = metadata[route.worker] {
                forward(payload, path: head.path, client: client, route: route, info: info)
            } else if installed[id] != nil, let startInstalled {
                awaitStartup(id: id, start: matches.isEmpty ? startInstalled : nil,
                             payload: payload, path: head.path, client: client)
            } else {
                sendJSON(to: client, status: 503, object: ["error": ["message": "Model metadata is not available"]])
            }
            return
        }
        sendJSON(to: client, status: 404, object: ["error": ["message": "Unsupported path \(head.path)"]])
    }

    private func modelID(for requested: String) -> String? {
        if installed[requested] != nil { return requested }
        let live = Self.resolve(requested, in: routes)
        if routes.contains(where: { $0.id == requested }) { return live?.id }
        let names = installed.values.lazy.filter { $0.name.caseInsensitiveCompare(requested) == .orderedSame }.prefix(2)
        guard let named = names.first else { return live?.id }
        guard names.count == 1,
              !routes.contains(where: { $0.id != named.id && $0.matchesName(requested) }) else { return nil }
        return named.id
    }

    private func awaitStartup(id: String, start: (@MainActor (String) async throws -> Void)?,
                              payload: [String: Any], path: String, client: Client) {
        let startup = startups[id] ?? Startup()
        client.pendingID = id
        client.deadline?.cancel()
        startup.waiters[ObjectIdentifier(client)] = { [weak self, weak client] readiness in
            guard let self, let client else { return }
            client.pendingID = nil
            switch readiness {
            case .ready(let route, let info):
                self.forward(payload, path: path, client: client, route: route, info: info)
            case .unavailable(let message):
                self.setDeadline(client, seconds: 15)
                self.sendJSON(to: client, status: 503, object: ["error": ["message": message]])
            }
        }
        // This connection serves exactly one request. Keep a read outstanding
        // so a client that abandons an approval prompt does not own it forever.
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { [weak self, weak client] _, _, _, _ in
            MainActor.assumeIsolated {
                if let client, client.pendingID != nil { self?.close(client) }
            }
        }
        guard startups[id] == nil else { return }
        startups[id] = startup
        startup.deadline = Task { [weak self, startupTimeout] in
            do { try await Task.sleep(for: startupTimeout) } catch { return }
            guard !Task.isCancelled else { return }
            self?.finishStartup(id, with: .unavailable("Timed out waiting for model startup and verified worker metadata"))
        }
        startup.task = Task { [weak self] in
            do {
                try Task.checkCancellation()
                try await start?(id)
                while !Task.isCancelled, let self {
                    let matches = self.routes.lazy.filter { $0.id == id }.prefix(2)
                    if matches.count > 1 {
                        self.finishStartup(id, with: .unavailable("Multiple workers claim this model ID"))
                        return
                    }
                    if let route = matches.first {
                        if let info = self.metadata[route.worker] {
                            self.finishStartup(id, with: .ready(route, info))
                            return
                        }
                        self.enqueueProbe(route.worker)
                        self.startProbes()
                    }
                    try await Task.sleep(for: .milliseconds(250))
                }
            } catch {
                if !Task.isCancelled { self?.finishStartup(id, with: .unavailable(error.localizedDescription)) }
            }
        }
    }

    private func finishStartup(_ id: String, with result: Readiness) {
        guard let startup = startups.removeValue(forKey: id) else { return }
        startup.cancel()
        for respond in startup.waiters.values { respond(result) }
    }

    private func forward(_ payload: [String: Any], path: String, client: Client, route: Route, info: ModelInfo) {
        guard let body = try? JSONSerialization.data(withJSONObject: info.forwarding(payload, budget: route.reasoningBudget)) else {
            sendJSON(to: client, status: 500, object: ["error": ["message": "Failed to encode routed request"]])
            return
        }
        routedRequests += 1
        client.worker = route.worker
        setDeadline(client, seconds: 600)
        client.task = Task { [weak self, weak client] in
            await Self.proxy(path: path, body: body, to: route.worker.port, connection: client?.connection)
            guard let self, let client else { return }
            self.close(client)
        }
    }

    nonisolated static func resolve(_ requested: String, in routes: [Route]) -> Route? {
        guard !requested.isEmpty else { return nil }
        // Advertised IDs always win over mutable display aliases (including an
        // alias that happens to be another installation's public ID).
        let ids = routes.lazy.filter { $0.id == requested }.prefix(2)
        if !ids.isEmpty { return ids.count == 1 ? ids.first : nil }
        let names = routes.lazy.filter { $0.matchesName(requested) }.prefix(2)
        return names.count == 1 ? names.first : nil
    }

    nonisolated static func applyThinkingHeadroom(_ payload: inout [String: Any], budget: ReasoningBudget) {
        if case .off = budget {
            payload["reasoning_budget_tokens"] = 0
            payload["enable_thinking"] = false
            var kwargs = (payload["chat_template_kwargs"] as? [String: Any]) ?? [:]
            kwargs["enable_thinking"] = false
            payload["chat_template_kwargs"] = kwargs
            return
        }
        // Match the pinned schema's canonical prediction limit and its aliases.
        let maxTokens = (payload["n_predict"] as? Int) ?? (payload["max_completion_tokens"] as? Int) ?? (payload["max_tokens"] as? Int) ?? 0
        guard maxTokens > 0 else { return }
        if payload["enable_thinking"] as? Bool == false ||
            (payload["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool == false { return }
        let key = payload["reasoning_budget_tokens"] != nil || payload["thinking_budget_tokens"] == nil
            ? "reasoning_budget_tokens" : "thinking_budget_tokens"
        var cap = maxTokens / 2
        if case .tokens(let configured) = budget { cap = min(configured, cap) }
        if let value = payload[key] {
            guard let existing = value as? Int, existing == -1 || existing > cap else { return }
        }
        payload[key] = cap
    }

    private nonisolated static func proxy(path: String, body: Data, to targetPort: Int, connection: NWConnection?) async {
        guard !Task.isCancelled, let connection, let url = URL(string: "http://127.0.0.1:\(targetPort)\(path)") else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let session = LoopbackHTTP.session(timeout: 600)
        defer { session.invalidateAndCancel() }
        var sentHeaders = false
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, !(300..<400).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let limit = 32 * 1024 * 1024
            guard response.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
            let type = http.mimeType ?? ""
            let contentType = ["text/event-stream", "application/json", "text/plain"].contains(type) ? type : "application/octet-stream"
            let header = "HTTP/1.1 \(http.statusCode) Response\r\nContent-Type: \(contentType)\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            sentHeaders = true
            try await sendRaw(Data(header.utf8), on: connection)
            try await withTaskCancellationHandler {
                var count = 0, chunk = Data()
                chunk.reserveCapacity(4096)
                for try await byte in bytes {
                    count += 1
                    guard count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
                    chunk.append(byte)
                    if byte == 0x0A || chunk.count >= 4096 {
                        try await sendChunk(chunk, on: connection)
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty { try await sendChunk(chunk, on: connection) }
                try await sendRaw(Data("0\r\n\r\n".utf8), on: connection)
            } onCancel: { bytes.task.cancel() }
        } catch {
            // Once streaming started, close the incomplete chunked message.
            // Sending a second HTTP response would corrupt the first one.
            guard !sentHeaders, !Task.isCancelled else { return }
            let errBody = (try? JSONSerialization.data(withJSONObject: ["error": ["message": error.localizedDescription]])) ?? Data("{\"error\":\"upstream failed\"}".utf8)
            let resp = Data("HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\nContent-Length: \(errBody.count)\r\nConnection: close\r\n\r\n".utf8) + errBody
            try? await sendRaw(resp, on: connection)
        }
    }

    private nonisolated static func sendChunk(_ body: Data, on connection: NWConnection) async throws {
        var frame = Data(String(body.count, radix: 16).utf8)
        frame.reserveCapacity(frame.count + body.count + 4)
        frame.append(contentsOf: [13, 10])
        frame.append(body)
        frame.append(contentsOf: [13, 10])
        try await sendRaw(frame, on: connection)
    }

    private nonisolated static func sendRaw(_ data: Data, on connection: NWConnection) async throws {
        try Task.checkCancellation()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    private func sendJSON(to client: Client, status: Int, object: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let reason = status == 200 ? "OK" : status == 400 ? "Bad Request" : status == 404 ? "Not Found" : "Error"
        let header = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        let response = Data(header.utf8) + body
        client.connection.send(content: response, completion: .contentProcessed { [weak self, weak client] _ in
            MainActor.assumeIsolated {
                if let client { self?.close(client) }
            }
        })
    }
}
