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
    nonisolated static let toolRepairKey = "routerToolRepairEnabled"
    nonisolated static let autopilotModeKey = "autopilotMode"
    nonisolated static let cloudAnthropicModelKey = "autopilotAnthropicModel"
    nonisolated static let cloudOpenAIModelKey = "autopilotOpenAIModel"
    nonisolated static let defaultPort: UInt16 = 11435

    private static let routedPaths: Set<String> = [
        "/v1/chat/completions",
        "/v1/completions",
        "/v1/messages",
        "/v1/messages/count_tokens",
        "/v1/responses",
        "/v1/responses/input_tokens",
        "/v1/embeddings"
    ]

    struct ModelStats: Equatable, Sendable {
        var requests = 0
        var promptTokens = 0
        var cachedTokens = 0
        var toolRepairs = 0
        var lastDecodeTokPerSec: Double? = nil
        fileprivate var splashTiming = false
        fileprivate var timingWorker: Worker?

        var cacheHitPercent: Int? {
            guard promptTokens > 0 else { return nil }
            return min(100, Int((Double(cachedTokens) / Double(promptTokens) * 100.0).rounded()))
        }
    }

    struct Installed: Equatable {
        let id: String
        let name: String
        let context: Int
        var status: String = "stopped"
        var isMLX: Bool = false
        var isSplash: Bool = false
        var hasVision: Bool = false
        var decodeTokPerSec: Double? = nil
        var startPlan: String? = nil
        var toolCallValid: Bool? = nil
        var prefillTokPerSec: Double? = nil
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
        let reasoningBudget: ReasoningBudget? // nil when the worker has no llama.cpp reasoning-budget contract
        var sleeping = false
        var isSplash = false

        func matchesName(_ name: String) -> Bool {
            alias.caseInsensitiveCompare(name) == .orderedSame ||
            originalName.caseInsensitiveCompare(name) == .orderedSame
        }
    }

    struct ModelInfo {
        let wireID: String
        let context: Int?
        let advertised: [String: Any]
        var capabilities = ModelCapabilities()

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

        func forwarding(_ payload: [String: Any], budget: ReasoningBudget?, path: String = "/v1/chat/completions") -> [String: Any] {
            var body = payload
            body["model"] = wireID
            if let budget, path == "/v1/chat/completions" || path == "/v1/completions" {
                if budget == .off && capabilities.thinking != true {
                    // A numeric server budget doesn't imply an enable_thinking template switch.
                    body["reasoning_budget_tokens"] = 0
                } else {
                    LocalModelRouter.applyThinkingHeadroom(&body, budget: budget)
                }
            }
            return body
        }
    }

    @Published private(set) var running = false
    @Published private(set) var port: UInt16 = defaultPort
    @Published private(set) var lastError: String? = nil
    @Published private(set) var routedRequests = 0
    @Published private(set) var stats: [String: ModelStats] = [:]
    @Published var autopilotMode: AutopilotMode = .localOnly
    @Published var escalateNextTurn = false
    @Published var anthropicSessionKey = ""
    @Published var openAISessionKey = ""
    @Published private(set) var ledger: AutopilotLedger = AutopilotLedger()
    @Published private(set) var recentEvents: [ActiveAgentEvent] = []
    @Published private(set) var lastCacheBust: (model: String, detail: String, at: Date)? = nil

    private var routes: [Route] = []
    @Published private var installed: [String: Installed] = [:]
    @Published private var roleAliases: [String: String] = [:]
    private var startInstalled: (@MainActor (String) async throws -> Void)?
    /// Requests that arrived while no model was reported yet (an app relaunch while clients keep
    /// sending; the library loads a moment later). They resume once it is, or fail after a short wait.
    private var awaitingLibrary: [UUID: () -> Void] = [:]
    private let startupTimeout: Duration
    private let upstreamOverrides: [CloudUpstream: URL]
    private var cacheBustTracker = CacheBustTracker()
    private var startups: [String: Startup] = [:]
    @Published private var metadata: [Worker: ModelInfo] = [:]
    var didDiscoverWorker: (() -> Void)?
    private var probes: [Worker: Task<Void, Never>] = [:]
    private var probeQueue: [Worker] = []
    private var listener: NWListener?
    private var clients = [ObjectIdentifier: Client]()
    var hasActiveClients: Bool { !clients.isEmpty }

    private static let headerEnd = Data("\r\n\r\n".utf8)
    private static let headerLimit = 64 * 1024
    private static let bodyLimit = 8 * 1024 * 1024

    var baseURLString: String { "http://127.0.0.1:\(port)/v1" }

    init(startupTimeout: Duration = .seconds(180), upstreamOverrides: [CloudUpstream: URL] = [:]) {
        self.startupTimeout = startupTimeout
        self.upstreamOverrides = upstreamOverrides
        if let raw = UserDefaults.standard.string(forKey: Self.autopilotModeKey),
           let saved = AutopilotMode(rawValue: raw) {
            self.autopilotMode = saved
        }
        self.ledger = AutopilotLedger.load()
    }

    func setAutopilotMode(_ mode: AutopilotMode) {
        autopilotMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Self.autopilotModeKey)
        if mode == .localOnly { escalateNextTurn = false }
    }

    func resetLedger() {
        ledger = AutopilotLedger()
        recentEvents = []
        lastCacheBust = nil
        try? ledger.save()
    }

    func clearCacheBustAlert() {
        lastCacheBust = nil
    }

    private func cloudTargetModel(for upstream: CloudUpstream, requested: String?) -> String {
        if let requested, TierClassifier.classify(model: requested, path: "")?.upstream == upstream {
            return requested
        }
        let key = upstream == .anthropic ? Self.cloudAnthropicModelKey : Self.cloudOpenAIModelKey
        if let saved = UserDefaults.standard.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines), !saved.isEmpty {
            return saved
        }
        return upstream.defaultModel
    }

    private func realAuthHeaders(from clientAuth: [(String, String)], upstream: CloudUpstream) -> [(String, String)] {
        let filtered = clientAuth.filter { _, value in
            let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !lower.isEmpty && lower != "roster-local" && lower != "bearer roster-local"
        }
        if !filtered.isEmpty { return filtered }
        switch upstream {
        case .anthropic:
            let key = anthropicSessionKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? [] : [("x-api-key", key)]
        case .openai:
            let key = openAISessionKey.trimmingCharacters(in: .whitespacesAndNewlines)
            return key.isEmpty ? [] : [("authorization", "Bearer \(key)")]
        }
    }

    // Unknown tools on a stopped model can be probed after launch. A measured pass can
    // establish support on older workers, but never override a live negative /props.
    private func compatibleCapabilities(for workload: LocalWorkload, id: String, info: ModelInfo?,
                                        allowProbe: Bool = false) -> ModelCapabilities? {
        let features = capabilities(id: id, info: info)
        guard !workload.unsupportedMedia, !workload.needsVision || features.vision == true else { return nil }
        if workload.needsTools {
            if features.tools == false { return nil }
            if features.tools == nil, installed[id]?.toolCallValid != true, !(allowProbe && info == nil) { return nil }
        }
        return features
    }

    private struct Candidate {
        let id: String
        let context: Int
        let assignment: Int
        let availability: Int
        let tools: Int
        let thinking: Bool
        let decode: Double
        let prefill: Double

        func preferred(to other: Candidate, for tier: ClientTier, workload: LocalWorkload) -> Bool {
            // Rank fit before speed. A requested output limit is a ceiling, not a reason
            // to reject a model or send the request to the cloud.
            func fit(_ size: Int) -> Int {
                if size == 0 { return 1 }
                if workload.nearContextLimit(size) { return 0 }
                return workload.outputLimit <= size - workload.inputTokens ? 3 : 2
            }
            let fitHere = fit(context), fitThere = fit(other.context)
            if fitHere != fitThere { return fitHere > fitThere }
            if fitHere < 3, context != other.context { return context > other.context }
            if assignment != other.assignment { return assignment > other.assignment }
            if (tier == .code || workload.needsTools), tools != other.tools { return tools > other.tools }
            if workload.thinkingEnabled ?? (tier == .deep), thinking != other.thinking { return thinking }
            if availability != other.availability { return availability > other.availability }
            if tier != .fast, context != other.context { return context > other.context }
            if workload.inputTokens >= 2048, prefill != other.prefill { return prefill > other.prefill }
            if decode != other.decode { return decode > other.decode }
            if prefill != other.prefill { return prefill > other.prefill }
            return id < other.id
        }
    }

    private func resolveLocalTarget(for tier: ClientTier, workload: LocalWorkload) -> String? {
        var best: Candidate?
        let assigned = roleAliases[tier.role.aliasID]
        let vision = workload.needsVision ? roleAliases[ModelRole.vision.aliasID] : nil
        forEachListedModel { id, _, context, info, status, route in
            let model = installed[id]
            if info == nil, let plan = model?.startPlan, plan != "start" { return }
            guard let caps = compatibleCapabilities(for: workload, id: id, info: info, allowProbe: true) else { return }
            let tools: Int
            if caps.tools == false || model?.toolCallValid == false { tools = 0 }
            else if model?.toolCallValid == true { tools = 3 }
            else { tools = caps.tools == true ? 2 : 1 }
            let decode = model?.decodeTokPerSec ?? stats(for: id, isSplash: model?.isSplash == true)?.lastDecodeTokPerSec
            let thinking = caps.thinking == true && route?.reasoningBudget != .off
            let candidate = Candidate(id: id, context: context ?? 0,
                                      assignment: id == assigned ? 2 : id == vision ? 1 : 0,
                                      availability: info == nil ? 0 : status == "sleep" ? 1 : 2,
                                      tools: tools, thinking: thinking,
                                      decode: decode ?? 0, prefill: model?.prefillTokPerSec ?? 0)
            if let best, !candidate.preferred(to: best, for: tier, workload: workload) { return }
            best = candidate
        }
        return best?.id
    }

    private func noCompatibleModel(_ client: Client) {
        sendJSON(to: client, status: 503, object: ["error": [
            "code": "no_compatible_local_model",
            "message": "No available local model supports this request. Check input modalities and tool support in /v1/models."
        ]])
    }

    private func recordAutopilot(clientName: String, tier: String, destination: String, modelName: String,
                                 modelID: String?, isCloud: Bool, promptTokens: Int, cachedTokens: Int,
                                 outputTokens: Int, toolRepairs: Int, decodeTPS: Double?,
                                 subagentOffloaded: Bool = false, loopRescued: Bool = false, note: String? = nil) {
        ledger.rollWeekIfNeeded()
        if isCloud {
            ledger.cloudRequests += 1
            ledger.cloudPromptTokens += max(0, promptTokens)
            ledger.cloudOutputTokens += max(0, outputTokens)
        } else {
            ledger.localRequests += 1
            ledger.localPromptTokens += max(0, promptTokens)
            ledger.localCachedTokens += max(0, cachedTokens)
            ledger.localOutputTokens += max(0, outputTokens)
        }
        if subagentOffloaded { ledger.subagentsOffloaded += 1 }
        if loopRescued { ledger.loopsRescued += 1 }
        ledger.toolRepairs += max(0, toolRepairs)

        var eventNote = note
        if !isCloud, let modelID, let bust = cacheBustTracker.observe(modelID: modelID, promptTokens: promptTokens, cachedTokens: cachedTokens) {
            ledger.cacheBustAlerts += 1
            lastCacheBust = (modelName, bust, Date())
            eventNote = eventNote ?? bust
        }
        try? ledger.save()

        let hitPercent: Int? = promptTokens > 0 ? min(100, Int((Double(max(0, cachedTokens)) / Double(promptTokens) * 100.0).rounded())) : nil
        let event = ActiveAgentEvent(client: clientName, tier: tier, destination: destination, modelName: modelName,
                                     decodeTPS: decodeTPS, cacheHitPercent: isCloud ? nil : hitPercent, note: eventNote)
        recentEvents.insert(event, at: 0)
        if recentEvents.count > 12 { recentEvents.removeLast(recentEvents.count - 12) }
    }

    func updateInstalled(_ models: [Installed], start: @escaping @MainActor (String) async throws -> Void) {
        startInstalled = start
        defer {
            if !installed.isEmpty, !awaitingLibrary.isEmpty {
                let waiting = Array(awaitingLibrary.values)
                awaitingLibrary = [:]
                waiting.forEach { $0() }
            }
        }
        guard installed.count != models.count || models.contains(where: { installed[$0.id] != $0 }) else { return }
        installed = Dictionary(models.lazy.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for id in startups.keys where installed[id] == nil {
            finishStartup(id, with: .unavailable("Model is no longer installed"))
        }
    }

    func updateRoleAliases(_ aliases: [String: String]) {
        guard roleAliases != aliases else { return }
        roleAliases = aliases
    }

    func stats(for id: String, isSplash: Bool = false) -> ModelStats? {
        guard var entry = stats[id] else { return nil }
        if entry.splashTiming != isSplash || entry.timingWorker.flatMap({ metadata[$0] }) == nil { entry.lastDecodeTokPerSec = nil }
        return entry
    }

    private func recordStats(worker: Worker, isSplash: Bool, promptTokens: Int, cachedTokens: Int, toolRepairs: Int, decodeTokPerSec: Double? = nil) {
        var entry = stats[worker.id] ?? ModelStats()
        entry.requests += 1
        entry.promptTokens += max(0, promptTokens)
        entry.cachedTokens += max(0, cachedTokens)
        entry.toolRepairs += max(0, toolRepairs)
        if let tps = decodeTokPerSec, tps.isFinite, tps > 0 {
            if entry.timingWorker != worker || entry.splashTiming != isSplash { entry.lastDecodeTokPerSec = nil }
            entry.timingWorker = worker
            entry.splashTiming = isSplash
            let smoothed = entry.lastDecodeTokPerSec.map { $0 * 0.7 + tps * 0.3 } ?? tps
            entry.lastDecodeTokPerSec = (smoothed * 10.0).rounded() / 10.0
        }
        stats[worker.id] = entry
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
                var info = data.flatMap { ModelInfo(data: $0, id: worker.id) }
                // /props is cached during sleep. Failure must not make a valid
                // OpenAI worker undiscoverable or promote its advertised overrides.
                if info != nil, !Task.isCancelled,
                   let properties = try? await LoopbackHTTP.data(from: URL(string: "/props", relativeTo: url)!, session: session, limit: 512 * 1024) {
                    info?.capabilities = .reported(by: properties)
                }
                guard !Task.isCancelled, let self else { return }
                self.probes.removeValue(forKey: worker)
                if let info {
                    self.metadata[worker] = info
                    self.didDiscoverWorker?()
                }
                self.startProbes()
            }
        }
    }

    func context(for worker: Worker) -> Int? { metadata[worker]?.context }
    func capabilities(for worker: Worker) -> ModelCapabilities? { metadata[worker]?.capabilities }

    private func capabilities(id: String, info: ModelInfo?) -> ModelCapabilities {
        let live = info?.capabilities ?? ModelCapabilities()
        guard let model = installed[id] else { return live }
        return live.resolvingUnknowns(from: .launch(vision: model.hasVision, mlx: model.isMLX, splash: model.isSplash))
    }

    func snippet(for worker: Worker, client: ClientSnippet) -> String? {
        guard let info = metadata[worker], let context = info.context else { return nil }
        return client.render(modelID: running ? worker.id : info.wireID,
                             baseURL: running ? baseURLString : "http://127.0.0.1:\(worker.port)/v1",
                             contextTokens: context, capabilities: capabilities(id: worker.id, info: info))
    }

    // Discovery and automatic selection share the catalog. Plans can rank cold
    // starts, but forwarding always requires a verified worker and wire ID.
    private func forEachListedModel(_ visit: (String, String, Int?, ModelInfo?, String, Route?) -> Void) {
        var listed = Set<String>()
        for route in routes {
            guard let info = metadata[route.worker], listed.insert(route.id).inserted else { continue }
            let model = installed[route.id]
            visit(route.id, model?.name ?? route.alias, info.context ?? model?.context, info, route.sleeping ? "sleep" : "ready", route)
        }
        for id in installed.keys.sorted() where !listed.contains(id) {
            if let model = installed[id] { visit(id, model.name, model.context, nil, model.status, nil) }
        }
    }

    func openCodeProvider() -> [String: Any]? {
        guard running else { return nil }
        var models: [String: [String: Any]] = [:]
        forEachListedModel { id, name, context, info, _, _ in
            if let context {
                models[id] = ClientSnippet.openCodeModel(name: name, context: context, capabilities: capabilities(id: id, info: info))
            }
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
        /// Extra response header lines ("Name: value\r\n") for this request, e.g. a loop nudge.
        var responseHeaders = ""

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
        let extraHeaders: [(String, String)]
        let clientAuthHeaders: [(String, String)]
        let rosterHeaders: [String: String]

        init(method: String, path: String, contentLength: Int, extraHeaders: [(String, String)] = [],
             clientAuthHeaders: [(String, String)] = [], rosterHeaders: [String: String] = [:]) {
            self.method = method
            self.path = path
            self.contentLength = contentLength
            self.extraHeaders = extraHeaders
            self.clientAuthHeaders = clientAuthHeaders
            self.rosterHeaders = rosterHeaders
        }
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
        var extra: [(String, String)] = []
        for header in ["anthropic-version", "anthropic-beta"] {
            if let value = fields[header], !value.isEmpty { extra.append((header, value)) }
        }
        var auth: [(String, String)] = []
        for header in ["authorization", "x-api-key"] {
            if let value = fields[header], !value.isEmpty { auth.append((header, value)) }
        }
        var rosterHdrs: [String: String] = [:]
        for header in ["x-roster-escalate", "x-roster-tier", "x-roster-mode"] {
            if let value = fields[header], !value.isEmpty { rosterHdrs[header] = value }
        }
        return RequestHead(method: method, path: path, contentLength: length, extraHeaders: extra,
                           clientAuthHeaders: auth, rosterHeaders: rosterHdrs)
    }

    private func handle(_ head: RequestHead, body: Data, client: Client) {
        if head.method == "GET" && head.path == "/health" {
            sendJSON(to: client, status: 200, object: ["status": "ok", "models": metadata.count])
            return
        }
        if head.method == "GET" && head.path == "/v1/roster/autopilot" {
            let events: [[String: Any]] = recentEvents.map { ev in
                var row: [String: Any] = [
                    "client": ev.client,
                    "tier": ev.tier,
                    "destination": ev.destination,
                    "model": ev.modelName
                ]
                if let tps = ev.decodeTPS { row["decode_tps"] = tps }
                if let hit = ev.cacheHitPercent { row["cache_hit_percent"] = hit }
                if let note = ev.note { row["note"] = note }
                return row
            }
            var ledgerObj: [String: Any] = [
                "local_requests": ledger.localRequests,
                "cloud_requests": ledger.cloudRequests,
                "local_prompt_tokens": ledger.localPromptTokens,
                "local_cached_tokens": ledger.localCachedTokens,
                "local_output_tokens": ledger.localOutputTokens,
                "cloud_prompt_tokens": ledger.cloudPromptTokens,
                "cloud_output_tokens": ledger.cloudOutputTokens,
                "subagents_offloaded": ledger.subagentsOffloaded,
                "loops_rescued": ledger.loopsRescued,
                "tool_repairs": ledger.toolRepairs,
                "cache_bust_alerts": ledger.cacheBustAlerts,
                "estimated_saved_usd": ledger.estimatedSavedUSD
            ]
            if let share = ledger.localSharePercent { ledgerObj["local_share_percent"] = share }
            sendJSON(to: client, status: 200, object: [
                "mode": autopilotMode.rawValue,
                "uses_cloud": autopilotMode.usesCloud,
                "roles": roleAliases,
                "ledger": ledgerObj,
                "recent_events": events
            ])
            return
        }
        if head.method == "GET" && head.path == "/v1/models" {
            var rows: [[String: Any]] = []
            var listedByID: [String: [String: Any]] = [:]
            forEachListedModel { id, name, context, info, status, _ in
                var row = info?.advertised ?? ["id": id, "object": "model", "owned_by": "roster"]
                row["roster_name"] = name
                row["roster_status"] = status
                row["roster_capabilities"] = capabilities(id: id, info: info).discovery
                if status == "stopped", let plan = installed[id]?.startPlan { row["roster_start_plan"] = plan }
                if installed[id]?.isMLX == true { row["roster_backend"] = "mlx" }
                if installed[id]?.isSplash == true {
                    row["roster_backend"] = "splash"
                    // A running worker's own row says how many requests it serves at once.
                    row["roster_parallel_slots"] = ((info?.advertised["meta"] as? [String: Any])?["total_slots"] as? Int) ?? 1
                }
                if let tps = installed[id]?.decodeTokPerSec ?? stats(for: id, isSplash: installed[id]?.isSplash == true)?.lastDecodeTokPerSec { row["roster_decode_tps"] = tps }
                if let context, info?.context == nil {
                    var meta = row["meta"] as? [String: Any] ?? [:]
                    meta["n_ctx"] = context
                    row["meta"] = meta
                }
                rows.append(row)
                listedByID[id] = row
            }
            for alias in roleAliases.keys.sorted() {
                guard let targetID = roleAliases[alias], let target = listedByID[targetID] else { continue }
                var roleRow: [String: Any] = [
                    "id": alias,
                    "object": "model",
                    "owned_by": "roster",
                    "roster_role": alias.hasPrefix("roster/") ? String(alias.dropFirst("roster/".count)) : alias,
                    "roster_target": targetID
                ]
                if let name = target["roster_name"] { roleRow["roster_name"] = name }
                if let status = target["roster_status"] { roleRow["roster_status"] = status }
                if let plan = target["roster_start_plan"] { roleRow["roster_start_plan"] = plan }
                if let meta = target["meta"] { roleRow["meta"] = meta }
                for key in ["roster_capabilities", "roster_backend", "roster_parallel_slots"] { roleRow[key] = target[key] }
                rows.append(roleRow)
            }
            sendJSON(to: client, status: 200, object: ["object": "list", "data": rows])
            return
        }
        if head.method == "POST" && Self.routedPaths.contains(head.path) {
            guard var payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                sendJSON(to: client, status: 400, object: ["error": ["message": "Request body must be a JSON object"]])
                return
            }
            guard let requested = payload["model"] as? String, !requested.isEmpty else {
                sendJSON(to: client, status: 400, object: ["error": ["message": "A model ID is required"]])
                return
            }
            let exactID = modelID(for: requested)
            let classified = exactID == nil ? TierClassifier.classify(model: requested, path: head.path) : nil
            let clientName = TierClassifier.inferClientName(path: head.path, extraHeaders: head.extraHeaders)
            let headerTier = head.rosterHeaders["x-roster-tier"].flatMap { ClientTier(rawValue: $0.lowercased()) }
            let tier: ClientTier = headerTier
                ?? (requested == ModelRole.fast.aliasID ? .fast : requested == ModelRole.deep.aliasID ? .deep : classified?.tier ?? .code)
            let upstream = classified?.upstream ?? TierClassifier.upstream(for: head.path)

            let frontier = TierClassifier.extractFrontierEscalation(path: head.path, payload: payload)
            if frontier.triggered { payload = frontier.strippedPayload }
            let manualEscalate = frontier.triggered || head.rosterHeaders["x-roster-escalate"] == "1" || escalateNextTurn

            // Shield mode: cloud primary turns go straight to pinned upstream; fast/subagent tiers run locally.
            if autopilotMode == .shield, let classified, tier != .fast {
                let auth = realAuthHeaders(from: head.clientAuthHeaders, upstream: classified.upstream)
                if !auth.isEmpty {
                    let targetModel = cloudTargetModel(for: classified.upstream, requested: requested)
                    client.responseHeaders += "X-Roster-Route: cloud-primary; tier=\(tier.rawValue)\r\n"
                    forwardCloud(payload, path: head.path, extraHeaders: head.extraHeaders, authHeaders: auth,
                                 upstream: classified.upstream, targetModel: targetModel, client: client,
                                 clientName: clientName, tier: tier.rawValue, destination: "Cloud", loopRescued: false, note: nil)
                    return
                }
            }

            let workload = classified != nil || autopilotMode == .localFirst ? LocalWorkload(payload) : nil
            let resolvedID: String?
            if let exactID {
                resolvedID = exactID
            } else if classified != nil, let workload {
                guard let target = resolveLocalTarget(for: tier, workload: workload) else {
                    noCompatibleModel(client)
                    return
                }
                resolvedID = target
            } else {
                resolvedID = nil
            }

            guard var id = resolvedID else {
                if exactID == nil && classified == nil && installed.isEmpty && routes.isEmpty {
                    let key = UUID()
                    awaitingLibrary[key] = { [weak self] in self?.handle(head, body: body, client: client) }
                    Task { @MainActor [weak self] in
                        try? await Task.sleep(for: .seconds(15))
                        guard let self, self.awaitingLibrary.removeValue(forKey: key) != nil else { return }
                        self.sendJSON(to: client, status: 404, object: ["error": ["message": "Unknown or ambiguous model. Use an ID from /v1/models."]])
                    }
                    return
                }
                sendJSON(to: client, status: 404, object: ["error": ["message": "Unknown or ambiguous model. Use an ID from /v1/models."]])
                return
            }

            let loopVerdict = RouterToolLoop.verdict(path: head.path, payload: payload)
            var escalationReason: String? = nil
            if autopilotMode == .localFirst, let workload {
                let info = routes.first(where: { $0.id == id }).flatMap { metadata[$0.worker] }
                if manualEscalate {
                    escalationReason = "manual"
                } else if compatibleCapabilities(for: workload, id: id, info: info) != nil {
                    if case .block = loopVerdict { escalationReason = "tool_loop" }
                    else if let localCtx = info?.context ?? installed[id]?.context,
                            workload.nearContextLimit(localCtx) {
                        escalationReason = "context_limit"
                    }
                }
            }

            if let reason = escalationReason, let workload {
                if manualEscalate { escalateNextTurn = false }
                if let deepID = roleAliases[ModelRole.deep.aliasID],
                   deepID != id,
                   installed[deepID] != nil || routes.contains(where: { $0.id == deepID }) {
                    let info = routes.first(where: { $0.id == deepID }).flatMap { metadata[$0.worker] }
                    guard compatibleCapabilities(for: workload, id: deepID, info: info, allowProbe: true) != nil else {
                        noCompatibleModel(client)
                        return
                    }
                    id = deepID
                    client.responseHeaders += "X-Roster-Route: local-escalated; reason=\(reason)\r\n"
                } else {
                    let auth = realAuthHeaders(from: head.clientAuthHeaders, upstream: upstream)
                    if !auth.isEmpty {
                        let targetModel = cloudTargetModel(for: upstream, requested: classified != nil ? requested : nil)
                        client.responseHeaders += "X-Roster-Route: cloud-escalated; reason=\(reason)\r\n"
                        forwardCloud(payload, path: head.path, extraHeaders: head.extraHeaders, authHeaders: auth,
                                     upstream: upstream, targetModel: targetModel, client: client,
                                     clientName: clientName, tier: tier.rawValue, destination: "Escalated",
                                     loopRescued: reason == "tool_loop",
                                     note: reason == "tool_loop" ? "Loop rescued" : reason == "context_limit" ? "Context escalated" : "Frontier turn")
                        return
                    }
                }
            }

            var loopNudged = false
            switch loopVerdict {
            case .pass: break
            case let .nudge(run):
                payload = RouterToolLoop.nudged(path: head.path, payload: payload, run: run)
                client.responseHeaders += "X-Roster-Loop: nudge; \(run.header)\r\n"
                loopNudged = true
            case let .block(run):
                if escalationReason == nil || id == resolvedID {
                    sendJSON(to: client, status: 400, object: ["error": [
                        "code": "repeated_tool_loop",
                        "message": run.refusal
                    ]])
                    return
                }
            }

            let isShieldOffload = autopilotMode == .shield && classified != nil && tier == .fast
            if classified != nil {
                payload = PayloadNormalizer.forLocal(payload, path: head.path)
            }
            if isShieldOffload {
                client.responseHeaders += "X-Roster-Route: local-shield; tier=fast\r\n"
            } else if classified != nil && !client.responseHeaders.contains("X-Roster-Route:") {
                let routeKind = autopilotMode == .localOnly ? "local-only" : "local-primary"
                client.responseHeaders += "X-Roster-Route: \(routeKind); tier=\(tier.rawValue)\r\n"
            }

            let isFastRole = requested == ModelRole.fast.aliasID || tier == .fast
            let routeMeta = LocalRouteContext(clientName: clientName, tier: tier.rawValue,
                                              automaticWorkload: classified != nil || id != resolvedID ? workload : nil,
                                              destination: isShieldOffload ? "Shield" : (escalationReason != nil ? "Escalated" : "Local"),
                                              subagentOffloaded: isShieldOffload,
                                              loopRescued: escalationReason == "tool_loop",
                                              note: isShieldOffload ? "Subagent local" : (loopNudged ? "Loop nudged" : nil))
            let matches = routes.lazy.filter { $0.id == id }.prefix(2)
            if matches.count > 1 {
                sendJSON(to: client, status: 503, object: ["error": ["message": "Multiple workers claim this model ID"]])
            } else if startups[id] == nil, let route = matches.first, let info = metadata[route.worker] {
                forward(payload, path: head.path, extraHeaders: head.extraHeaders, client: client, route: route, info: info,
                        disableThinkingByDefault: isFastRole, routeMeta: routeMeta)
            } else if installed[id] != nil, let startInstalled {
                awaitStartup(id: id, start: matches.isEmpty ? startInstalled : nil,
                             payload: payload, path: head.path, extraHeaders: head.extraHeaders, client: client,
                             disableThinkingByDefault: isFastRole, routeMeta: routeMeta)
            } else {
                sendJSON(to: client, status: 503, object: ["error": ["message": "Model metadata is not available"]])
            }
            return
        }
        sendJSON(to: client, status: 404, object: ["error": ["message": "Unsupported path \(head.path)"]])
    }

    private func modelID(for requested: String) -> String? {
        if let target = roleAliases[requested],
           installed[target] != nil || routes.contains(where: { $0.id == target }) {
            return target
        }
        if installed[requested] != nil { return requested }
        let live = Self.resolve(requested, in: routes)
        if routes.contains(where: { $0.id == requested }) { return live?.id }
        let names = installed.values.lazy.filter { $0.name.caseInsensitiveCompare(requested) == .orderedSame }.prefix(2)
        guard let named = names.first else { return live?.id }
        guard names.count == 1,
              !routes.contains(where: { $0.id != named.id && $0.matchesName(requested) }) else { return nil }
        return named.id
    }

    private struct LocalRouteContext: Sendable {
        let clientName: String
        let tier: String
        let automaticWorkload: LocalWorkload?
        let destination: String
        let subagentOffloaded: Bool
        let loopRescued: Bool
        let note: String?
    }

    private func awaitStartup(id: String, start: (@MainActor (String) async throws -> Void)?,
                              payload: [String: Any], path: String, extraHeaders: [(String, String)], client: Client,
                              disableThinkingByDefault: Bool = false, routeMeta: LocalRouteContext) {
        let startup = startups[id] ?? Startup()
        client.pendingID = id
        client.deadline?.cancel()
        startup.waiters[ObjectIdentifier(client)] = { [weak self, weak client] readiness in
            guard let self, let client else { return }
            client.pendingID = nil
            switch readiness {
            case .ready(let route, let info):
                if let workload = routeMeta.automaticWorkload,
                   self.compatibleCapabilities(for: workload, id: route.id, info: info) == nil {
                    self.noCompatibleModel(client)
                    return
                }
                self.forward(payload, path: path, extraHeaders: extraHeaders, client: client, route: route, info: info,
                             disableThinkingByDefault: disableThinkingByDefault, routeMeta: routeMeta)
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

    private func forward(_ payload: [String: Any], path: String, extraHeaders: [(String, String)], client: Client, route: Route, info: ModelInfo,
                         disableThinkingByDefault: Bool = false, routeMeta: LocalRouteContext) {
        let callerSetThinking = payload["enable_thinking"] != nil ||
            payload["reasoning_effort"] != nil || payload["reasoning"] != nil || payload["thinking"] != nil ||
            payload["reasoning_budget_tokens"] != nil ||
            payload["thinking_budget_tokens"] != nil ||
            (payload["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] != nil
        // Caller controls win, and Splash has no numeric thinking-budget contract.
        var budget = route.isSplash || callerSetThinking ? nil : route.reasoningBudget
        if disableThinkingByDefault && budget == .runtimeDefault { budget = .off }
        guard let body = try? JSONSerialization.data(withJSONObject: info.forwarding(payload, budget: budget, path: path)) else {
            sendJSON(to: client, status: 500, object: ["error": ["message": "Failed to encode routed request"]])
            return
        }
        let hadTools = (payload["tools"] as? [Any])?.isEmpty == false
        let repairEnabled = UserDefaults.standard.object(forKey: Self.toolRepairKey) as? Bool ?? true
        routedRequests += 1
        client.worker = route.worker
        setDeadline(client, seconds: 600)
        client.task = Task { [weak self, weak client] in
            let metrics = await Self.proxy(path: path, body: body, extraHeaders: extraHeaders, to: route.worker.port,
                                           hadTools: hadTools, repairEnabled: repairEnabled, connection: client?.connection,
                                           responseHeaders: client?.responseHeaders ?? "")
            guard let self, let client else { return }
            if let metrics {
                self.recordStats(worker: route.worker, isSplash: route.isSplash, promptTokens: metrics.promptTokens,
                                 cachedTokens: metrics.cachedTokens, toolRepairs: metrics.toolRepairs,
                                 decodeTokPerSec: metrics.decodeTokPerSec)
                self.recordAutopilot(clientName: routeMeta.clientName, tier: routeMeta.tier, destination: routeMeta.destination,
                                     modelName: self.installed[route.id]?.name ?? route.alias, modelID: route.id, isCloud: false,
                                     promptTokens: metrics.promptTokens, cachedTokens: metrics.cachedTokens,
                                     outputTokens: metrics.outputTokens, toolRepairs: metrics.toolRepairs,
                                     decodeTPS: metrics.decodeTokPerSec, subagentOffloaded: routeMeta.subagentOffloaded,
                                     loopRescued: routeMeta.loopRescued, note: routeMeta.note)
            }
            self.close(client)
        }
    }

    private func forwardCloud(_ payload: [String: Any], path: String, extraHeaders: [(String, String)],
                              authHeaders: [(String, String)], upstream: CloudUpstream, targetModel: String,
                              client: Client, clientName: String, tier: String, destination: String,
                              loopRescued: Bool, note: String?) {
        let sanitized = PayloadNormalizer.forCloud(payload, path: path, upstream: upstream, targetModel: targetModel)
        guard let body = try? JSONSerialization.data(withJSONObject: sanitized) else {
            sendJSON(to: client, status: 500, object: ["error": ["message": "Failed to encode cloud request"]])
            return
        }
        let base = upstreamOverrides[upstream] ?? upstream.baseURL
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else {
            sendJSON(to: client, status: 500, object: ["error": ["message": "Invalid upstream URL"]])
            return
        }
        routedRequests += 1
        setDeadline(client, seconds: 300)
        client.task = Task { [weak self, weak client] in
            let metrics = await Self.proxyToCloud(url: url, body: body, extraHeaders: extraHeaders, authHeaders: authHeaders,
                                                  connection: client?.connection, responseHeaders: client?.responseHeaders ?? "")
            guard let self, let client else { return }
            if let metrics {
                self.recordAutopilot(clientName: clientName, tier: tier, destination: destination,
                                     modelName: targetModel, modelID: nil, isCloud: true,
                                     promptTokens: metrics.promptTokens, cachedTokens: 0,
                                     outputTokens: metrics.outputTokens, toolRepairs: 0,
                                     decodeTPS: nil, subagentOffloaded: false, loopRescued: loopRescued, note: note)
            }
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
            // Qwen templates reject enable_thinking=false combined with an effort level.
            payload.removeValue(forKey: "reasoning_effort")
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

    nonisolated static func repairChatResponse(_ data: Data, hadTools: Bool, repairEnabled: Bool = true) -> (data: Data, repaired: Int, promptTokens: Int, cachedTokens: Int, decodeTokPerSec: Double?) {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return (data, 0, 0, 0, nil)
        }
        let timings = object["timings"] as? [String: Any]
        let promptTokens = max(0, (timings?["prompt_n"] as? NSNumber)?.intValue ?? 0)
        let cachedTokens = max(0, (timings?["cache_n"] as? NSNumber)?.intValue ?? 0)
        let rawTPS = (timings?["predicted_per_second"] as? NSNumber)?.doubleValue
        let decodeTokPerSec = rawTPS.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        guard repairEnabled, hadTools, var choices = object["choices"] as? [[String: Any]] else {
            return (data, 0, promptTokens, cachedTokens, decodeTokPerSec)
        }
        var repaired = 0
        for index in choices.indices {
            guard var message = choices[index]["message"] as? [String: Any] else { continue }
            if var toolCalls = message["tool_calls"] as? [[String: Any]], !toolCalls.isEmpty {
                var changed = false
                for callIndex in toolCalls.indices {
                    guard var fn = toolCalls[callIndex]["function"] as? [String: Any],
                          let rawArgs = fn["arguments"] as? String else { continue }
                    if let fixed = repairJSONString(rawArgs), fixed != rawArgs {
                        fn["arguments"] = fixed
                        toolCalls[callIndex]["function"] = fn
                        repaired += 1
                        changed = true
                    }
                }
                if changed {
                    message["tool_calls"] = toolCalls
                    choices[index]["message"] = message
                }
            } else if let content = message["content"] as? String, content.contains("<tool_call>") {
                let (rescued, cleaned) = rescueToolCallTags(from: content)
                if !rescued.isEmpty {
                    message["tool_calls"] = rescued
                    message["content"] = cleaned.isEmpty ? NSNull() : cleaned
                    choices[index]["message"] = message
                    choices[index]["finish_reason"] = "tool_calls"
                    repaired += rescued.count
                }
            }
        }
        guard repaired > 0 else { return (data, 0, promptTokens, cachedTokens, decodeTokPerSec) }
        object["choices"] = choices
        let encoded = (try? JSONSerialization.data(withJSONObject: object)) ?? data
        return (encoded, repaired, promptTokens, cachedTokens, decodeTokPerSec)
    }

    private nonisolated static func repairJSONString(_ raw: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            if let newline = text.firstIndex(of: "\n") {
                text = String(text[text.index(after: newline)...])
            }
            if text.hasSuffix("```") {
                text = String(text.dropLast(3))
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // Remove trailing commas before closing } or ].
        if let regex = try? NSRegularExpression(pattern: ",\\s*([}\\]])") {
            let range = NSRange(text.startIndex..., in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1")
        }
        guard let data = text.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              parsed is [String: Any] || parsed is [Any] else { return nil }
        return text
    }

    private nonisolated static func rescueToolCallTags(from content: String) -> (calls: [[String: Any]], cleaned: String) {
        guard let regex = try? NSRegularExpression(pattern: "<tool_call>\\s*([\\s\\S]*?)\\s*</tool_call>") else {
            return ([], content)
        }
        let nsRange = NSRange(content.startIndex..., in: content)
        let matches = regex.matches(in: content, range: nsRange)
        guard !matches.isEmpty else { return ([], content) }
        var calls: [[String: Any]] = []
        var cleaned = content
        for match in matches.reversed() {
            guard let fullRange = Range(match.range, in: cleaned),
                  let innerRange = Range(match.range(at: 1), in: cleaned) else { continue }
            let rawInner = String(cleaned[innerRange]).trimmingCharacters(in: .whitespacesAndNewlines)
            let candidate = (try? JSONSerialization.jsonObject(with: Data(rawInner.utf8))) as? [String: Any]
                ?? repairJSONString(rawInner).flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            guard let obj = candidate, let name = obj["name"] as? String, !name.isEmpty else { continue }
            let argsString: String
            if let str = obj["arguments"] as? String {
                argsString = repairJSONString(str) ?? str
            } else if let dict = obj["arguments"] as? [String: Any],
                      let encoded = try? JSONSerialization.data(withJSONObject: dict) {
                argsString = String(decoding: encoded, as: UTF8.self)
            } else {
                argsString = "{}"
            }
            let call: [String: Any] = [
                "id": "call_roster_\(calls.count + 1)",
                "type": "function",
                "function": ["name": name, "arguments": argsString]
            ]
            calls.insert(call, at: 0)
            cleaned.removeSubrange(fullRange)
        }
        return (calls, cleaned.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    nonisolated static func extractSSECacheStats(from data: Data) -> (promptTokens: Int, cachedTokens: Int, decodeTokPerSec: Double?)? {
        guard data.range(of: Data("\"timings\"".utf8)) != nil else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(separator: "\n") {
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard payload.hasPrefix("{"),
                  let obj = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any],
                  let timings = obj["timings"] as? [String: Any] else { continue }
            let promptN = max(0, (timings["prompt_n"] as? NSNumber)?.intValue ?? 0)
            let cacheN = max(0, (timings["cache_n"] as? NSNumber)?.intValue ?? 0)
            let rawTPS = (timings["predicted_per_second"] as? NSNumber)?.doubleValue
            let tps = rawTPS.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
            if promptN > 0 || cacheN > 0 || tps != nil { return (promptN, cacheN, tps) }
        }
        return nil
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? {
            nil
        }
    }

    private nonisolated static func extractUsageTokens(from data: Data) -> (prompt: Int, output: Int) {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return (0, 0) }
        if let timings = obj["timings"] as? [String: Any] {
            let p = max(0, (timings["prompt_n"] as? NSNumber)?.intValue ?? 0)
            let o = max(0, (timings["predicted_n"] as? NSNumber)?.intValue ?? 0)
            if p > 0 || o > 0 { return (p, o) }
        }
        if let usage = obj["usage"] as? [String: Any] {
            let p = max(0, (usage["input_tokens"] as? NSNumber)?.intValue ?? (usage["prompt_tokens"] as? NSNumber)?.intValue ?? 0)
            let o = max(0, (usage["output_tokens"] as? NSNumber)?.intValue ?? (usage["completion_tokens"] as? NSNumber)?.intValue ?? 0)
            return (p, o)
        }
        return (0, 0)
    }

    private nonisolated static func proxy(path: String, body: Data, extraHeaders: [(String, String)], to targetPort: Int,
                                          hadTools: Bool, repairEnabled: Bool, connection: NWConnection?,
                                          responseHeaders: String = "") async -> (promptTokens: Int, cachedTokens: Int, outputTokens: Int, toolRepairs: Int, decodeTokPerSec: Double?)? {
        guard !Task.isCancelled, let connection, let url = URL(string: "http://127.0.0.1:\(targetPort)\(path)") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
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
            if http.statusCode == 200 && path == "/v1/chat/completions" && contentType == "application/json" {
                var buffered = Data()
                try await withTaskCancellationHandler {
                    for try await byte in bytes {
                        guard buffered.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
                        buffered.append(byte)
                    }
                } onCancel: { bytes.task.cancel() }
                let result = repairChatResponse(buffered, hadTools: hadTools, repairEnabled: repairEnabled)
                let usage = extractUsageTokens(from: buffered)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(result.data.count)\r\n\(responseHeaders)Connection: close\r\n\r\n"
                sentHeaders = true
                try await sendRaw(Data(header.utf8) + result.data, on: connection)
                return (max(result.promptTokens, usage.prompt), result.cachedTokens, usage.output, result.repaired, result.decodeTokPerSec)
            }
            let header = "HTTP/1.1 \(http.statusCode) Response\r\nContent-Type: \(contentType)\r\nTransfer-Encoding: chunked\r\n\(responseHeaders)Connection: close\r\n\r\n"
            sentHeaders = true
            try await sendRaw(Data(header.utf8), on: connection)
            var ssePrompt = 0, sseCached = 0, sseOutput = 0
            var sseTPS: Double? = nil
            try await withTaskCancellationHandler {
                var count = 0, chunk = Data()
                chunk.reserveCapacity(4096)
                for try await byte in bytes {
                    count += 1
                    guard count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
                    chunk.append(byte)
                    if byte == 0x0A || chunk.count >= 4096 {
                        if contentType == "text/event-stream", let stats = extractSSECacheStats(from: chunk) {
                            ssePrompt = stats.promptTokens
                            sseCached = stats.cachedTokens
                            if let t = stats.decodeTokPerSec { sseTPS = t }
                        } else if contentType == "application/json" {
                            let u = extractUsageTokens(from: chunk)
                            if u.prompt > 0 { ssePrompt = u.prompt }
                            if u.output > 0 { sseOutput = u.output }
                        }
                        try await sendChunk(chunk, on: connection)
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty {
                    if contentType == "text/event-stream", let stats = extractSSECacheStats(from: chunk) {
                        ssePrompt = stats.promptTokens
                        sseCached = stats.cachedTokens
                        if let t = stats.decodeTokPerSec { sseTPS = t }
                    } else if contentType == "application/json" {
                        let u = extractUsageTokens(from: chunk)
                        if u.prompt > 0 { ssePrompt = u.prompt }
                        if u.output > 0 { sseOutput = u.output }
                    }
                    try await sendChunk(chunk, on: connection)
                }
                try await sendRaw(Data("0\r\n\r\n".utf8), on: connection)
            } onCancel: { bytes.task.cancel() }
            return http.statusCode == 200 ? (ssePrompt, sseCached, sseOutput, 0, sseTPS) : nil
        } catch {
            // Once streaming started, close the incomplete chunked message.
            // Sending a second HTTP response would corrupt the first one.
            guard !sentHeaders, !Task.isCancelled else { return nil }
            let errBody = (try? JSONSerialization.data(withJSONObject: ["error": ["message": error.localizedDescription]])) ?? Data("{\"error\":\"upstream failed\"}".utf8)
            let resp = Data("HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\nContent-Length: \(errBody.count)\r\nConnection: close\r\n\r\n".utf8) + errBody
            try? await sendRaw(resp, on: connection)
            return nil
        }
    }

    private nonisolated static func proxyToCloud(url: URL, body: Data, extraHeaders: [(String, String)],
                                                 authHeaders: [(String, String)], connection: NWConnection?,
                                                 responseHeaders: String = "") async -> (promptTokens: Int, outputTokens: Int)? {
        guard !Task.isCancelled, let connection else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (name, value) in extraHeaders { request.setValue(value, forHTTPHeaderField: name) }
        for (name, value) in authHeaders { request.setValue(value, forHTTPHeaderField: name) }
        request.httpBody = body
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.timeoutIntervalForRequest = 300
        config.timeoutIntervalForResource = 300
        let session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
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
            let header = "HTTP/1.1 \(http.statusCode) Response\r\nContent-Type: \(contentType)\r\nTransfer-Encoding: chunked\r\n\(responseHeaders)Connection: close\r\n\r\n"
            sentHeaders = true
            try await sendRaw(Data(header.utf8), on: connection)
            var promptTokens = 0, outputTokens = 0
            try await withTaskCancellationHandler {
                var count = 0, chunk = Data()
                chunk.reserveCapacity(4096)
                for try await byte in bytes {
                    count += 1
                    guard count <= limit else { throw URLError(.dataLengthExceedsMaximum) }
                    chunk.append(byte)
                    if byte == 0x0A || chunk.count >= 4096 {
                        if contentType == "application/json" {
                            let u = extractUsageTokens(from: chunk)
                            if u.prompt > 0 { promptTokens = u.prompt }
                            if u.output > 0 { outputTokens = u.output }
                        }
                        try await sendChunk(chunk, on: connection)
                        chunk.removeAll(keepingCapacity: true)
                    }
                }
                if !chunk.isEmpty {
                    if contentType == "application/json" {
                        let u = extractUsageTokens(from: chunk)
                        if u.prompt > 0 { promptTokens = u.prompt }
                        if u.output > 0 { outputTokens = u.output }
                    }
                    try await sendChunk(chunk, on: connection)
                }
                try await sendRaw(Data("0\r\n\r\n".utf8), on: connection)
            } onCancel: { bytes.task.cancel() }
            return http.statusCode == 200 ? (promptTokens, outputTokens) : nil
        } catch {
            guard !sentHeaders, !Task.isCancelled else { return nil }
            let errBody = (try? JSONSerialization.data(withJSONObject: ["error": ["message": error.localizedDescription]])) ?? Data("{\"error\":\"cloud upstream failed\"}".utf8)
            let resp = Data("HTTP/1.1 502 Bad Gateway\r\nContent-Type: application/json\r\nContent-Length: \(errBody.count)\r\nConnection: close\r\n\r\n".utf8) + errBody
            try? await sendRaw(resp, on: connection)
            return nil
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
