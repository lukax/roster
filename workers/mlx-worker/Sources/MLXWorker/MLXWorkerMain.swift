import Darwin
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Network

// Loopback-only native MLX inference worker implementing Roster's ADR-0002 contract
// with tool calling, multi-turn KV prefix cache reuse, Anthropic SSE, and OpenAI Responses.
struct WorkerConfig: Sendable {
    var modelPath = ""
    var alias = ""
    var host = "127.0.0.1"
    var port: UInt16 = 8091
    var ctxSize = 65_536
    var sleepIdleSeconds = 900
    var temp: Float = 0.6
    var topP: Float = 0.95
    var minP: Float = 0.0
    var repeatPenalty: Float = 1.0
    var kvBits: Int? = 8
    var prefillStepSize: Int = ProcessInfo.processInfo.physicalMemory >= 34_359_738_368 ? 1024 : 512
    var idleSwitchToken: String? = ProcessInfo.processInfo.environment["ROSTER_IDLE_SWITCH_TOKEN"]

    static func parse(_ args: [String]) -> WorkerConfig? {
        var cfg = WorkerConfig()
        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--help", "-h":
                print("""
                mlx-worker 1.3.0 (mlx-swift)
                Usage: mlx-worker --model DIR --port PORT [--alias NAME] [--host 127.0.0.1]
                                  [--ctx-size N] [--sleep-idle-seconds N]
                                  [--kv-bits 4|8|16] [--prefill-step-size N]
                                  [--temp F] [--top-p F] [--min-p F] [--repeat-penalty F]
                                  [--reasoning-budget N] [--capabilities LIST]
                """)
                exit(0)
            case "--version":
                print("mlx-worker 1.3.0 (mlx-swift)")
                exit(0)
            case "--model":
                guard i + 1 < args.count else { return nil }
                cfg.modelPath = args[i + 1]; i += 2
            case "--alias":
                guard i + 1 < args.count else { return nil }
                cfg.alias = args[i + 1]; i += 2
            case "--host":
                guard i + 1 < args.count else { return nil }
                cfg.host = args[i + 1]; i += 2
            case "--port":
                guard i + 1 < args.count, let p = UInt16(args[i + 1]), p >= 1024 else { return nil }
                cfg.port = p; i += 2
            case "--ctx-size":
                guard i + 1 < args.count, let n = Int(args[i + 1]), n > 0 else { return nil }
                cfg.ctxSize = n; i += 2
            case "--sleep-idle-seconds":
                guard i + 1 < args.count, let n = Int(args[i + 1]), n >= -1 else { return nil }
                cfg.sleepIdleSeconds = n; i += 2
            case "--temp", "--temperature":
                guard i + 1 < args.count, let v = Float(args[i + 1]) else { return nil }
                cfg.temp = v; i += 2
            case "--top-p":
                guard i + 1 < args.count, let v = Float(args[i + 1]) else { return nil }
                cfg.topP = v; i += 2
            case "--min-p":
                guard i + 1 < args.count, let v = Float(args[i + 1]) else { return nil }
                cfg.minP = v; i += 2
            case "--repeat-penalty":
                guard i + 1 < args.count, let v = Float(args[i + 1]) else { return nil }
                cfg.repeatPenalty = v; i += 2
            case "--kv-bits":
                guard i + 1 < args.count, let n = Int(args[i + 1]) else { return nil }
                if n == 0 || n == 16 { cfg.kvBits = nil }
                else if n == 4 || n == 8 { cfg.kvBits = n }
                else { return nil }
                i += 2
            case "--prefill-step-size":
                guard i + 1 < args.count, let n = Int(args[i + 1]), n >= 64 else { return nil }
                cfg.prefillStepSize = n; i += 2
            case "--reasoning-budget", "--capabilities", "--parallel":
                i += 2
            default:
                i += 1
            }
        }
        guard !cfg.modelPath.isEmpty else { return nil }
        if cfg.alias.isEmpty {
            cfg.alias = URL(fileURLWithPath: cfg.modelPath).lastPathComponent
        }
        return cfg
    }
}

struct CapturedToolCall: Sendable {
    let id: String
    let name: String
    let argumentsJSON: String
}

private func normalizeToolSpecs(_ rawTools: [[String: Any]]?) -> [[String: any Sendable]]? {
    guard let rawTools, !rawTools.isEmpty else { return nil }
    var specs: [[String: any Sendable]] = []
    for tool in rawTools {
        if tool["type"] as? String == "function", let fn = tool["function"] as? [String: Any] {
            var fnDict: [String: any Sendable] = [:]
            for (k, v) in fn { fnDict[k] = templateValue(v) }
            specs.append(["type": "function", "function": fnDict])
        } else if let name = tool["name"] as? String, !name.isEmpty {
            // Anthropic tool schema: {name, description, input_schema}
            var fnDict: [String: any Sendable] = ["name": name]
            if let desc = tool["description"] as? String { fnDict["description"] = desc }
            if let schema = tool["input_schema"] { fnDict["parameters"] = templateValue(schema) }
            specs.append(["type": "function", "function": fnDict])
        }
    }
    return specs.isEmpty ? nil : specs
}

// ModelContainer.perform serializes access. Release the previous slot before allocating
// another: admission reserves one live context, including while serving a cache miss.
private final class PrefixCacheBox: @unchecked Sendable {
    private var slot: (tokens: [Int32], caches: [KVCache], allTrimmable: Bool, mtpContinuation: Qwen4MTPContinuation?)?
    var hasSlot: Bool { slot != nil }

    func clear() { slot = nil }

    func takeMatch(for tokens: [Int32]?, keepSuffix: Int) -> (caches: [KVCache], cachedTokens: Int, mtpContinuation: Qwen4MTPContinuation?)? {
        defer { clear() }
        guard let tokens, let slot else { return nil }
        let minOffset = slot.caches.lazy.map(\.offset).min() ?? 0
        let maxOffset = slot.caches.lazy.map(\.offset).max() ?? 0
        if !slot.allTrimmable {
            // Hybrid recurrent/DeltaNet caches cannot be rewound, but an exact
            // prefix match (trim == 0) reuses the entire prior turn cleanly.
            guard minOffset > 0, minOffset == maxOffset,
                  slot.tokens.count >= minOffset,
                  tokens.count - keepSuffix >= minOffset else { return nil }
            for i in 0..<minOffset where tokens[i] != slot.tokens[i] { return nil }
            return (slot.caches, minOffset, slot.mtpContinuation)
        }
        let limit = min(tokens.count - keepSuffix, slot.tokens.count, minOffset)
        var common = 0
        while common < limit && tokens[common] == slot.tokens[common] { common += 1 }
        guard common > 0 else { return nil }
        for layer in slot.caches where layer.offset != common {
            let amount = layer.offset - common
            guard layer.trim(amount) == amount, layer.offset == common else { return nil }
        }
        return (slot.caches, common, nil)
    }

    func store(tokens: @autoclosure () -> [Int32], caches: [KVCache], mtpContinuation: Qwen4MTPContinuation? = nil) {
        guard !caches.isEmpty, caches.allSatisfy({ $0.offset > 0 }) else { return }
        let allTrimmable = caches.allSatisfy(\.isTrimmable)
        slot = (tokens(), caches, allTrimmable, mtpContinuation)
    }
}

struct WorkerRequestError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

actor MLXEngine {
    let config: WorkerConfig
    private var container: ModelContainer?
    private var wiredTicket: WiredMemoryTicket?
    private var loading: Task<ModelContainer, Error>?
    private var shuttingDown = false
    private let prefixCache = PrefixCacheBox()
    private var sleeping = false
    private var activeRequests = 0
    private var lastActivity = ContinuousClock.now

    init(config: WorkerConfig) {
        self.config = config
    }

    var isSleeping: Bool { sleeping }

    private func loadModel() async throws -> ModelContainer {
        for alias in ["qwen4_moe", "qwen4_moe_text"] {
            await LLMTypeRegistry.shared.registerModelType(alias) { data in
                let configuration = try JSONDecoder().decode(Qwen4MoEConfiguration.self, from: data)
                try configuration.validateModelConfiguration()
                return Qwen4MoEModel(configuration)
            }
        }
        let dir = URL(fileURLWithPath: config.modelPath, isDirectory: true)
        let loaded = try await LLMModelFactory.shared.loadContainer(from: dir, using: LocalTokenizerLoader())
        await loaded.perform { context in
            if let qwen4 = context.model as? Qwen4MoEModel {
                let fused = qwen4.prepareFusedProjections()
                fputs("Qwen4MoEModel: fused GDN=\(fused.gdn) attn=\(fused.attn) mlp=\(fused.mlp) mtp=\(fused.mtp)\n", stderr)
            }
        }
        let modelBytes = (try? await loaded.memory())?.total ?? 0
        let reservationMiB = Int(ProcessInfo.processInfo.environment["ROSTER_RESERVATION_MIB"] ?? "") ?? 0
        let wiredCap = reservationMiB > 0 ? reservationMiB * 1024 * 1024 : nil
        let policy = WiredSumPolicy(cap: wiredCap)
        let ticketSize = max(modelBytes + 512 * 1024 * 1024, (wiredCap ?? 0) / 2)
        let ticket = policy.ticket(size: ticketSize, kind: .active)
        wiredTicket = ticket
        Memory.cacheLimit = min(512 * 1024 * 1024, max(128 * 1024 * 1024, modelBytes / 8))
        // Warm up both prefill and decode Metal kernels before serving the first user request.
        let warmupParams = GenerateParameters(
            maxTokens: 2,
            kvBits: config.kvBits,
            kvGroupSize: 64,
            quantizedKVStart: 512,
            temperature: 0.0,
            prefillStepSize: config.prefillStepSize
        )
        _ = try? await loaded.perform { context in
            let warmupPrompt = String(repeating: "hello ", count: 32)
            let input = try await context.processor.prepare(input: UserInput(chat: [.user(warmupPrompt)]))
            let cache = try context.model.newCache(parameters: warmupParams)
            let stream = try MLXLMCommon.generate(input: input, cache: cache, parameters: warmupParams, context: context, wiredMemoryTicket: ticket)
            for await _ in stream {}
        }
        container = loaded
        sleeping = false
        lastActivity = .now
        return loaded
    }

    func ensureLoaded() async throws -> ModelContainer {
        guard !shuttingDown else { throw WorkerRequestError(status: 503, message: "Worker is shutting down") }
        if let container { return container }
        if let loading { return try await loading.value }
        let task = Task {
            defer { loading = nil }
            return try await loadModel()
        }
        loading = task
        return try await task.value
    }

    func checkIdleSleep() {
        guard config.sleepIdleSeconds > 0, activeRequests == 0, !sleeping, container != nil else { return }
        if ContinuousClock.now - lastActivity >= .seconds(config.sleepIdleSeconds) {
            container = nil
            wiredTicket = nil
            prefixCache.clear()
            Memory.clearCache()
            sleeping = true
        }
    }

    func beginSleepShutdown() -> Bool {
        guard sleeping, activeRequests == 0, loading == nil else { return false }
        shuttingDown = true
        return true
    }

    struct GenerationStats: Sendable {
        let text: String
        let toolCalls: [CapturedToolCall]
        let promptTokens: Int
        let cachedTokens: Int
        let predictedTokens: Int
        let promptTokPerSec: Double
        let decodeTokPerSec: Double
        let reachedLimit: Bool
        var mtpEnabled = false

        var finishReason: String { reachedLimit ? "length" : toolCalls.isEmpty ? "stop" : "tool_calls" }
        var anthropicStopReason: String { reachedLimit ? "max_tokens" : toolCalls.isEmpty ? "end_turn" : "tool_use" }
        var responseStatus: String { reachedLimit ? "incomplete" : "completed" }
        var incompleteDetails: Any { reachedLimit ? ["reason": "max_output_tokens"] : NSNull() }
    }

    func countTokens(messages: [RawChatMessage], tools: [[String: any Sendable]]?) async throws -> Int {
        activeRequests += 1
        defer { activeRequests -= 1; lastActivity = .now }
        let model = try await ensureLoaded()
        return try await model.perform { context -> Int in
            let lmInput = try await RawChatMessage.prepare(messages, tools: tools, in: context)
            return lmInput.text.tokens.size
        }
    }

    func generate(messages: [RawChatMessage], tools: [[String: any Sendable]]?, maxTokens: Int,
                  temperature: Float?, topP: Float?, cachePrompt: Bool,
                  retainText: Bool = true, onStart: (@Sendable (Int) async -> Void)? = nil,
                  onChunk: (@Sendable (String) async -> Void)? = nil) async throws -> GenerationStats {
        activeRequests += 1
        defer {
            activeRequests -= 1
            lastActivity = .now
        }
        let model = try await ensureLoaded()
        let contextLimit = config.ctxSize
        let defaults = GenerateParameters(
            kvBits: config.kvBits,
            kvGroupSize: 64,
            quantizedKVStart: 512,
            temperature: temperature ?? config.temp,
            topP: topP ?? config.topP,
            minP: config.minP,
            repetitionPenalty: config.repeatPenalty > 1.0 ? config.repeatPenalty : nil,
            prefillStepSize: config.prefillStepSize
        )
        let cacheBox = prefixCache
        let ticket = wiredTicket
        return try await model.perform { context -> GenerationStats in
            var fullText = ""
            var capturedCalls: [CapturedToolCall] = []
            var reachedLimit = false
            var cachedTokens = 0
            var predictedTokens = 0
            var promptTPS = 0.0
            var decodeTPS = 0.0

            let lmInput = try await RawChatMessage.prepare(messages, tools: tools, in: context)
            let tokens = lmInput.text.tokens
            let promptTokens = tokens.size
            guard promptTokens > 0, promptTokens < contextLimit else {
                throw WorkerRequestError(status: 400, message: "Prompt has \(promptTokens) tokens; expected 1..<\(contextLimit)")
            }
            var params = defaults
            let outputLimit = min(maxTokens > 0 ? maxTokens : 2048, contextLimit - promptTokens)
            params.maxTokens = outputLimit
            let flatTokens = cachePrompt && cacheBox.hasSlot ? tokens.asArray(Int32.self) : nil

            var activeCache: [KVCache]
            var effectiveInput = lmInput
            var mtpCont: Qwen4MTPContinuation? = nil
            // The logits processor seeds its repeat penalty from the uncached input.
            let suffix = params.repetitionPenalty == nil ? 1 : params.repetitionContextSize
            if let match = cacheBox.takeMatch(for: flatTokens, keepSuffix: suffix) {
                activeCache = match.caches
                effectiveInput = LMInput(text: lmInput.text[match.cachedTokens...])
                cachedTokens = match.cachedTokens
                mtpCont = match.mtpContinuation
            } else {
                activeCache = try context.model.newCache(parameters: params)
            }

            if let qwen4 = context.model as? Qwen4MoEModel,
               params.repetitionPenalty == nil,
               ProcessInfo.processInfo.environment["ROSTER_SPECULATIVE"] != "0"
            {
                let cachedPrefix: [Int32] = cachedTokens > 0
                    ? Array((flatTokens ?? tokens.asArray(Int32.self)).prefix(cachedTokens))
                    : []
                let result: (stats: GenerationStats, allTokens: [Int32], mtpContinuation: Qwen4MTPContinuation?)
                if let ticket {
                    result = try await WiredMemoryTicket.withWiredLimit(ticket) {
                        try await runQwen4SpeculativeGeneration(
                            model: qwen4,
                            input: effectiveInput,
                            cache: activeCache,
                            parameters: params,
                            context: context,
                            tools: tools,
                            cachedPrefixTokens: cachedPrefix,
                            cachedTokens: cachedTokens,
                            mtpContinuation: mtpCont,
                            retainText: retainText,
                            onStart: onStart,
                            onChunk: onChunk
                        )
                    }
                } else {
                    result = try await runQwen4SpeculativeGeneration(
                        model: qwen4,
                        input: effectiveInput,
                        cache: activeCache,
                        parameters: params,
                        context: context,
                        tools: tools,
                        cachedPrefixTokens: cachedPrefix,
                        cachedTokens: cachedTokens,
                        mtpContinuation: mtpCont,
                        retainText: retainText,
                        onStart: onStart,
                        onChunk: onChunk
                    )
                }
                if cachePrompt, let minOffset = activeCache.lazy.map(\.offset).min(), minOffset > 0,
                   result.allTokens.count >= minOffset
                {
                    cacheBox.store(
                        tokens: Array(result.allTokens.prefix(minOffset)),
                        caches: activeCache,
                        mtpContinuation: result.mtpContinuation
                    )
                }
                return result.stats
            }

            let stream = try MLXLMCommon.generate(input: effectiveInput, cache: activeCache, parameters: params, context: context, wiredMemoryTicket: ticket)
            let needTextForHybridCache = cachePrompt && !activeCache.allSatisfy(\.isTrimmable)
            if let onStart { await onStart(promptTokens) }
            for await event in stream {
                switch event {
                case .chunk(let piece):
                    if retainText || needTextForHybridCache { fullText += piece }
                    if let onChunk { await onChunk(piece) }
                case .info(let info):
                    predictedTokens = info.generationTokenCount
                    // mlx-swift-lm 2.31.3 can report cancellation after exhausting its iterator copy.
                    reachedLimit = info.stopReason == .length || predictedTokens == outputLimit
                    promptTPS = info.promptTokensPerSecond.isFinite ? info.promptTokensPerSecond : 0
                    decodeTPS = info.tokensPerSecond.isFinite ? info.tokensPerSecond : 0
                case .toolCall(let call):
                    let rawArgs = call.function.arguments.mapValues { $0.anyValue }
                    let argsJSON: String
                    if let data = try? JSONSerialization.data(withJSONObject: rawArgs) {
                        argsJSON = String(decoding: data, as: UTF8.self)
                    } else {
                        argsJSON = "{}"
                    }
                    capturedCalls.append(CapturedToolCall(
                        id: "call_mlx_\(UUID().uuidString)",
                        name: call.function.name,
                        argumentsJSON: argsJSON
                    ))
                default:
                    break
                }
            }
            if cachePrompt {
                let promptVec = flatTokens ?? tokens.asArray(Int32.self)
                if activeCache.allSatisfy(\.isTrimmable) {
                    cacheBox.store(tokens: promptVec, caches: activeCache)
                } else if let minOffset = activeCache.lazy.map(\.offset).min(), minOffset > 0 {
                    var fullVec = promptVec
                    if !fullText.isEmpty {
                        fullVec.append(contentsOf: context.tokenizer.encode(text: fullText, addSpecialTokens: false).map(Int32.init))
                    }
                    if fullVec.count >= minOffset {
                        cacheBox.store(tokens: Array(fullVec.prefix(minOffset)), caches: activeCache)
                    }
                }
            }
            return GenerationStats(
                text: fullText,
                toolCalls: capturedCalls,
                promptTokens: promptTokens,
                cachedTokens: cachedTokens,
                predictedTokens: predictedTokens,
                promptTokPerSec: promptTPS,
                decodeTokPerSec: decodeTPS,
                reachedLimit: reachedLimit
            )
        }
    }
}

final class LoopbackServer: @unchecked Sendable {
    private let engine: MLXEngine
    private let config: WorkerConfig
    private let queue = DispatchQueue(label: "local.roster.mlx-worker.http")
    private var listener: NWListener?

    init(engine: MLXEngine, config: WorkerConfig) {
        self.engine = engine
        self.config = config
    }

    func start() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: config.port)!)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(connection: connection, framer: WorkerHTTPFramer())
    }

    private func receive(connection: NWConnection, framer: WorkerHTTPFramer) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { connection.cancel(); return }
            do throws(WorkerHTTPFramer.Rejection) {
                if let data, let (head, body) = try framer.append(data) {
                    Task { await self.dispatch(method: head.method, path: head.path, headers: head.headers, body: body, connection: connection) }
                    return
                }
                guard !isComplete, data?.isEmpty == false else { throw .malformed }
                self.receive(connection: connection, framer: framer)
            } catch {
                Task { await self.sendJSON(error.rawValue, ["error": ["message": error.message]], on: connection) }
            }
        }
    }

    private func send(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in cont.resume() })
        }
    }

    private func sendSSE(event: String?, object: [String: Any], on connection: NWConnection) async {
        guard let encoded = try? JSONSerialization.data(withJSONObject: object) else { return }
        var frame = Data()
        if let event { frame.append(Data("event: \(event)\n".utf8)) }
        frame.append(Data("data: ".utf8))
        frame.append(encoded)
        frame.append(Data("\n\n".utf8))
        await send(frame, on: connection)
    }

    private func sendJSON(_ status: Int, _ object: [String: Any], on connection: NWConnection) async {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        await send(Data(header.utf8) + body, on: connection)
        connection.cancel()
    }

    private func startStream(path: String, promptTokens: Int, on connection: NWConnection) async {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        await send(Data(head.utf8), on: connection)
        if path == "/v1/messages" {
            await sendSSE(event: "message_start", object: [
                "type": "message_start",
                "message": [
                    "id": "msg_mlx", "type": "message", "role": "assistant", "model": config.alias,
                    "content": [], "stop_reason": NSNull(), "usage": ["input_tokens": promptTokens, "output_tokens": 0]
                ]
            ], on: connection)
            await sendSSE(event: "content_block_start", object: [
                "type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]
            ], on: connection)
        }
    }

    private func extractMessages(path: String, payload: [String: Any]) throws -> [RawChatMessage] {
        if path == "/v1/completions" {
            return [RawChatMessage(role: .user, content: (payload["prompt"] as? String) ?? "")]
        }
        if path == "/v1/responses" || path == "/v1/responses/input_tokens" {
            var list: [RawChatMessage] = []
            if let instructions = payload["instructions"] as? String, !instructions.isEmpty {
                list.append(RawChatMessage(role: .system, content: instructions))
            }
            if let inputStr = payload["input"] as? String {
                list.append(RawChatMessage(role: .user, content: inputStr))
            } else if let inputArr = payload["input"] as? [[String: Any]] {
                list.append(contentsOf: try RawChatMessage.parse(inputArr, responses: true))
            }
            return list
        }
        var list = try RawChatMessage.parse((payload["messages"] as? [[String: Any]]) ?? [])
        if (path == "/v1/messages" || path == "/v1/messages/count_tokens"),
           let sys = payload["system"] as? String, !sys.isEmpty {
            list.insert(RawChatMessage(role: .system, content: sys), at: 0)
        }
        return list
    }

    private func dispatch(method: String, path: String, headers: [String: String], body: Data, connection: NWConnection) async {
        if method == "GET" && path == "/health" {
            await sendJSON(200, ["status": "ok"], on: connection)
            return
        }
        if method == "GET" && path == "/props" {
            let sleeping = await engine.isSleeping
            await sendJSON(200, [
                "is_sleeping": sleeping,
                "modalities": ["vision": false],
                "kv_bits": config.kvBits ?? 16,
                "prefill_step_size": config.prefillStepSize,
                "prefix_cache_slots": 1,
                "default_generation_settings": ["n_ctx": config.ctxSize]
            ], on: connection)
            return
        }
        if method == "GET" && path == "/v1/models" {
            await sendJSON(200, [
                "object": "list",
                "data": [[
                    "id": config.alias,
                    "object": "model",
                    "owned_by": "mlx-swift",
                    "capabilities": ["completion", "chat", "tools"],
                    "meta": ["n_ctx": config.ctxSize]
                ]]
            ], on: connection)
            return
        }
        if method == "POST" && path == "/roster/shutdown-if-sleeping" {
            guard let expected = config.idleSwitchToken, !expected.isEmpty,
                  headers["x-roster-idle-token"] == expected else {
                await sendJSON(403, ["error": ["message": "Invalid idle token"]], on: connection)
                return
            }
            if await engine.beginSleepShutdown() {
                await sendJSON(200, ["status": "shutting_down"], on: connection)
                exit(0)
            } else {
                await sendJSON(409, ["error": ["message": "Worker is awake"]], on: connection)
            }
            return
        }
        if method == "POST" && (path == "/v1/messages/count_tokens" || path == "/v1/responses/input_tokens") {
            guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                await sendJSON(400, ["error": ["message": "Invalid JSON body"]], on: connection)
                return
            }
            let tools = normalizeToolSpecs(payload["tools"] as? [[String: Any]])
            do {
                let messages = try extractMessages(path: path, payload: payload)
                let count = try await engine.countTokens(messages: messages, tools: tools)
                await sendJSON(200, ["input_tokens": count], on: connection)
            } catch {
                await sendJSON((error as? WorkerRequestError)?.status ?? 500, ["error": ["message": error.localizedDescription]], on: connection)
            }
            return
        }
        if method == "POST" && (path == "/v1/chat/completions" || path == "/v1/completions" || path == "/v1/messages" || path == "/v1/responses") {
            guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                await sendJSON(400, ["error": ["message": "Invalid JSON body"]], on: connection)
                return
            }
            let stream = (payload["stream"] as? Bool) ?? false
            let maxTokens = (payload["max_tokens"] as? Int) ?? (payload["max_completion_tokens"] as? Int) ?? (payload["max_output_tokens"] as? Int) ?? 2048
            let temp = (payload["temperature"] as? NSNumber)?.floatValue
            let topP = (payload["top_p"] as? NSNumber)?.floatValue
            let cachePrompt = (payload["cache_prompt"] as? Bool) ?? true
            let tools = normalizeToolSpecs(payload["tools"] as? [[String: Any]])
            let start: @Sendable (Int) async -> Void = { count in
                await self.startStream(path: path, promptTokens: count, on: connection)
            }

            do {
                let messages = try extractMessages(path: path, payload: payload)
                if stream && path == "/v1/chat/completions" {
                    let alias = config.alias
                    let stats = try await engine.generate(messages: messages, tools: tools, maxTokens: maxTokens, temperature: temp, topP: topP, cachePrompt: cachePrompt, retainText: false, onStart: start) { piece in
                        await self.sendSSE(event: nil, object: [
                            "id": "chatcmpl-mlx",
                            "object": "chat.completion.chunk",
                            "model": alias,
                            "choices": [["index": 0, "delta": ["content": piece], "finish_reason": NSNull()]]
                        ], on: connection)
                    }
                    if !stats.toolCalls.isEmpty {
                        let tcDeltas: [[String: Any]] = stats.toolCalls.enumerated().map { idx, tc in
                            ["index": idx, "id": tc.id, "type": "function", "function": ["name": tc.name, "arguments": tc.argumentsJSON]]
                        }
                        await sendSSE(event: nil, object: [
                            "id": "chatcmpl-mlx",
                            "object": "chat.completion.chunk",
                            "model": alias,
                            "choices": [["index": 0, "delta": ["tool_calls": tcDeltas], "finish_reason": NSNull()]]
                        ], on: connection)
                    }
                    await sendSSE(event: nil, object: [
                        "id": "chatcmpl-mlx",
                        "object": "chat.completion.chunk",
                        "model": alias,
                        "choices": [["index": 0, "delta": [:], "finish_reason": stats.finishReason]],
                        "timings": [
                            "prompt_n": stats.promptTokens,
                            "predicted_n": stats.predictedTokens,
                            "prompt_per_second": stats.promptTokPerSec,
                            "predicted_per_second": stats.decodeTokPerSec,
                            "cache_n": stats.cachedTokens
                        ]
                    ], on: connection)
                    await send(Data("data: [DONE]\n\n".utf8), on: connection)
                    connection.cancel()
                    return
                }

                if stream && path == "/v1/messages" {
                    let stats = try await engine.generate(messages: messages, tools: tools, maxTokens: maxTokens, temperature: temp, topP: topP, cachePrompt: cachePrompt, retainText: false, onStart: start) { piece in
                        await self.sendSSE(event: "content_block_delta", object: [
                            "type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": piece]
                        ], on: connection)
                    }
                    await sendSSE(event: "content_block_stop", object: ["type": "content_block_stop", "index": 0], on: connection)
                    for (offset, tc) in stats.toolCalls.enumerated() {
                        let blockIdx = offset + 1
                        await sendSSE(event: "content_block_start", object: [
                            "type": "content_block_start", "index": blockIdx,
                            "content_block": ["type": "tool_use", "id": tc.id, "name": tc.name, "input": [:]]
                        ], on: connection)
                        await sendSSE(event: "content_block_delta", object: [
                            "type": "content_block_delta", "index": blockIdx,
                            "delta": ["type": "input_json_delta", "partial_json": tc.argumentsJSON]
                        ], on: connection)
                        await sendSSE(event: "content_block_stop", object: ["type": "content_block_stop", "index": blockIdx], on: connection)
                    }
                    await sendSSE(event: "message_delta", object: [
                        "type": "message_delta",
                        "delta": ["stop_reason": stats.anthropicStopReason],
                        "usage": ["output_tokens": stats.predictedTokens]
                    ], on: connection)
                    await sendSSE(event: "message_stop", object: ["type": "message_stop"], on: connection)
                    connection.cancel()
                    return
                }

                if stream && path == "/v1/responses" {
                    let stats = try await engine.generate(messages: messages, tools: tools, maxTokens: maxTokens, temperature: temp, topP: topP, cachePrompt: cachePrompt, onStart: start) { piece in
                        await self.sendSSE(event: "response.output_text.delta", object: [
                            "type": "response.output_text.delta", "delta": piece
                        ], on: connection)
                    }
                    let event = "response.\(stats.responseStatus)"
                    await sendSSE(event: event, object: [
                        "type": event,
                        "response": [
                            "id": "resp_mlx", "object": "response", "model": config.alias, "status": stats.responseStatus,
                            "incomplete_details": stats.incompleteDetails,
                            "output_text": stats.text,
                            "usage": ["input_tokens": stats.promptTokens, "output_tokens": stats.predictedTokens]
                        ]
                    ], on: connection)
                    connection.cancel()
                    return
                }

                let stats = try await engine.generate(messages: messages, tools: tools, maxTokens: maxTokens, temperature: temp, topP: topP, cachePrompt: cachePrompt)
                let timings: [String: Any] = [
                    "prompt_n": stats.promptTokens,
                    "predicted_n": stats.predictedTokens,
                    "prompt_per_second": stats.promptTokPerSec,
                    "predicted_per_second": stats.decodeTokPerSec,
                    "roster_mtp_enabled": stats.mtpEnabled,
                    "cache_n": stats.cachedTokens
                ]
                if path == "/v1/messages" {
                    var blocks: [[String: Any]] = []
                    if !stats.text.isEmpty || stats.toolCalls.isEmpty {
                        blocks.append(["type": "text", "text": stats.text])
                    }
                    for tc in stats.toolCalls {
                        let inputObj = (try? JSONSerialization.jsonObject(with: Data(tc.argumentsJSON.utf8))) ?? [:]
                        blocks.append(["type": "tool_use", "id": tc.id, "name": tc.name, "input": inputObj])
                    }
                    await sendJSON(200, [
                        "id": "msg_mlx",
                        "type": "message",
                        "role": "assistant",
                        "model": config.alias,
                        "content": blocks,
                        "stop_reason": stats.anthropicStopReason,
                        "usage": ["input_tokens": stats.promptTokens, "output_tokens": stats.predictedTokens]
                    ], on: connection)
                } else if path == "/v1/responses" {
                    await sendJSON(200, [
                        "id": "resp_mlx",
                        "object": "response",
                        "model": config.alias,
                        "status": stats.responseStatus, "incomplete_details": stats.incompleteDetails,
                        "output": [[
                            "id": "msg_mlx", "type": "message", "role": "assistant", "status": stats.responseStatus,
                            "content": [["type": "output_text", "text": stats.text]]
                        ]],
                        "output_text": stats.text,
                        "usage": ["input_tokens": stats.promptTokens, "output_tokens": stats.predictedTokens]
                    ], on: connection)
                } else if path == "/v1/completions" {
                    await sendJSON(200, [
                        "object": "text_completion",
                        "model": config.alias,
                        "choices": [["text": stats.text, "finish_reason": stats.reachedLimit ? "length" : "stop"]],
                        "timings": timings
                    ], on: connection)
                } else {
                    var message: [String: Any] = ["role": "assistant", "content": stats.text.isEmpty && !stats.toolCalls.isEmpty ? NSNull() : stats.text]
                    if !stats.toolCalls.isEmpty {
                        message["tool_calls"] = stats.toolCalls.map { tc in
                            ["id": tc.id, "type": "function", "function": ["name": tc.name, "arguments": tc.argumentsJSON]]
                        }
                    }
                    await sendJSON(200, [
                        "id": "chatcmpl-mlx",
                        "object": "chat.completion",
                        "model": config.alias,
                        "choices": [["index": 0, "message": message, "finish_reason": stats.finishReason]],
                        "timings": timings
                    ], on: connection)
                }
            } catch {
                await sendJSON((error as? WorkerRequestError)?.status ?? 500, ["error": ["message": error.localizedDescription]], on: connection)
            }
            return
        }
        await sendJSON(404, ["error": ["message": "Unsupported path \(path)"]], on: connection)
    }
}

@main
struct MLXWorkerMain {
    static func main() async {
        guard let config = WorkerConfig.parse(CommandLine.arguments) else {
            fputs("Invalid arguments. Run with --help for usage.\n", stderr)
            exit(2)
        }
        let engine = MLXEngine(config: config)
        do {
            _ = try await engine.ensureLoaded()
            let server = LoopbackServer(engine: engine, config: config)
            try server.start()
            while true {
                try? await Task.sleep(for: .seconds(5))
                await engine.checkIdleSleep()
            }
        } catch {
            fputs("mlx-worker failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
