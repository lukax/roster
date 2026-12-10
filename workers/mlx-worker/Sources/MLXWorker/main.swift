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
                mlx-worker 1.2.0 (mlx-swift)
                Usage: mlx-worker --model DIR --port PORT [--alias NAME] [--host 127.0.0.1]
                                  [--ctx-size N] [--sleep-idle-seconds N]
                                  [--kv-bits 4|8|16] [--prefill-step-size N]
                                  [--temp F] [--top-p F] [--min-p F] [--repeat-penalty F]
                                  [--reasoning-budget N] [--capabilities LIST]
                """)
                exit(0)
            case "--version":
                print("mlx-worker 1.2.0 (mlx-swift)")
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

struct RawChatMessage: Sendable {
    let role: String
    let content: String
}

private func toSendableValue(_ value: Any) -> any Sendable {
    if let s = value as? String { return s }
    if let b = value as? Bool { return b }
    if let i = value as? Int { return i }
    if let d = value as? Double { return d }
    if let n = value as? NSNumber { return n.doubleValue }
    if let arr = value as? [Any] { return arr.map(toSendableValue) }
    if let dict = value as? [String: Any] {
        var out: [String: any Sendable] = [:]
        for (k, v) in dict { out[k] = toSendableValue(v) }
        return out
    }
    return ""
}

private func normalizeToolSpecs(_ rawTools: [[String: Any]]?) -> [[String: any Sendable]]? {
    guard let rawTools, !rawTools.isEmpty else { return nil }
    var specs: [[String: any Sendable]] = []
    for tool in rawTools {
        if tool["type"] as? String == "function", let fn = tool["function"] as? [String: Any] {
            var fnDict: [String: any Sendable] = [:]
            for (k, v) in fn { fnDict[k] = toSendableValue(v) }
            specs.append(["type": "function", "function": fnDict])
        } else if let name = tool["name"] as? String, !name.isEmpty {
            // Anthropic tool schema: {name, description, input_schema}
            var fnDict: [String: any Sendable] = ["name": name]
            if let desc = tool["description"] as? String { fnDict["description"] = desc }
            if let schema = tool["input_schema"] { fnDict["parameters"] = toSendableValue(schema) }
            specs.append(["type": "function", "function": fnDict])
        }
    }
    return specs.isEmpty ? nil : specs
}

private func parseRawMessages(_ raw: [[String: Any]]) -> [RawChatMessage] {
    var out: [RawChatMessage] = []
    for msg in raw {
        guard let role = msg["role"] as? String else { continue }
        if let str = msg["content"] as? String {
            out.append(RawChatMessage(role: role, content: str))
        } else if let parts = msg["content"] as? [[String: Any]] {
            var texts: [String] = []
            for part in parts {
                let ptype = part["type"] as? String ?? ""
                if ptype == "tool_result" {
                    let resultText: String
                    if let s = part["content"] as? String {
                        resultText = s
                    } else if let nested = part["content"] as? [[String: Any]] {
                        resultText = nested.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    } else {
                        resultText = ""
                    }
                    out.append(RawChatMessage(role: "tool", content: resultText))
                } else if let text = part["text"] as? String {
                    texts.append(text)
                }
            }
            if !texts.isEmpty {
                out.append(RawChatMessage(role: role, content: texts.joined(separator: "\n")))
            }
        }
    }
    return out
}

// ModelContainer.perform serializes access. Release the previous slot before allocating
// another: admission reserves one live context, including while serving a cache miss.
private final class PrefixCacheBox: @unchecked Sendable {
    private var slot: (tokens: [Int32], caches: [KVCache])?
    var hasSlot: Bool { slot != nil }

    func clear() { slot = nil }

    func takeMatch(for tokens: [Int32]?, keepSuffix: Int) -> (caches: [KVCache], cachedTokens: Int)? {
        defer { clear() }
        guard let tokens, let slot else { return nil }
        let limit = min(tokens.count - keepSuffix, slot.tokens.count, slot.caches.lazy.map(\.offset).min() ?? 0)
        var common = 0
        while common < limit && tokens[common] == slot.tokens[common] { common += 1 }
        guard common > 0 else { return nil }
        for layer in slot.caches where layer.offset != common {
            let amount = layer.offset - common
            guard layer.trim(amount) == amount, layer.offset == common else { return nil }
        }
        return (slot.caches, common)
    }

    func store(tokens: @autoclosure () -> [Int32], caches: [KVCache]) {
        guard !caches.isEmpty, caches.allSatisfy({ $0.isTrimmable && $0.offset > 0 }) else { return }
        slot = (tokens(), caches)
    }
}

private struct WorkerRequestError: LocalizedError {
    let status: Int
    let message: String
    var errorDescription: String? { message }
}

actor MLXEngine {
    let config: WorkerConfig
    private var container: ModelContainer?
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
        let dir = URL(fileURLWithPath: config.modelPath, isDirectory: true)
        let modelConfig = ModelConfiguration(directory: dir)
        let loaded = try await LLMModelFactory.shared.loadContainer(configuration: modelConfig)
        // 1-token silent warmup compiles Metal shaders before the first user prompt.
        let warmupParams = GenerateParameters(
            maxTokens: 1,
            kvBits: config.kvBits,
            kvGroupSize: 64,
            quantizedKVStart: 512,
            temperature: 0.0,
            prefillStepSize: config.prefillStepSize
        )
        _ = try? await loaded.perform { context in
            let input = try await context.processor.prepare(input: UserInput(chat: [.user("Hi")]))
            let cache = context.model.newCache(parameters: warmupParams)
            let stream = try MLXLMCommon.generate(input: input, cache: cache, parameters: warmupParams, context: context)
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
            let chatMessages: [Chat.Message] = messages.map { msg in
                switch msg.role {
                case "system": return .system(msg.content)
                case "assistant": return .assistant(msg.content)
                case "tool": return .tool(msg.content)
                default: return .user(msg.content)
                }
            }
            let userInput = UserInput(chat: chatMessages, tools: tools)
            let lmInput = try await context.processor.prepare(input: userInput)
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
        return try await model.perform { context -> GenerationStats in
            let chatMessages: [Chat.Message] = messages.map { msg in
                switch msg.role {
                case "system": return .system(msg.content)
                case "assistant": return .assistant(msg.content)
                case "tool": return .tool(msg.content)
                default: return .user(msg.content)
                }
            }
            let userInput = UserInput(chat: chatMessages, tools: tools)
            var fullText = ""
            var capturedCalls: [CapturedToolCall] = []
            var reachedLimit = false
            var cachedTokens = 0
            var predictedTokens = 0
            var promptTPS = 0.0
            var decodeTPS = 0.0

            let lmInput = try await context.processor.prepare(input: userInput)
            let tokens = lmInput.text.tokens
            let promptTokens = tokens.size
            guard promptTokens > 0, promptTokens < contextLimit else {
                throw WorkerRequestError(status: 400, message: "Prompt has \(promptTokens) tokens; expected 1..<\(contextLimit)")
            }
            var params = defaults
            params.maxTokens = min(maxTokens > 0 ? maxTokens : 2048, contextLimit - promptTokens)
            let flatTokens = cachePrompt && cacheBox.hasSlot ? tokens.asArray(Int32.self) : nil

            var activeCache: [KVCache]
            var effectiveInput = lmInput
            // The logits processor seeds its repeat penalty from the uncached input.
            let suffix = params.repetitionPenalty == nil ? 1 : params.repetitionContextSize
            if let match = cacheBox.takeMatch(for: flatTokens, keepSuffix: suffix) {
                activeCache = match.caches
                effectiveInput = LMInput(text: lmInput.text[match.cachedTokens...])
                cachedTokens = match.cachedTokens
            } else {
                activeCache = context.model.newCache(parameters: params)
            }

            let stream = try MLXLMCommon.generate(input: effectiveInput, cache: activeCache, parameters: params, context: context)
            if let onStart { await onStart(promptTokens) }
            for await event in stream {
                switch event {
                case .chunk(let piece):
                    if retainText { fullText += piece }
                    if let onChunk { await onChunk(piece) }
                case .info(let info):
                    reachedLimit = info.stopReason == .length
                    predictedTokens = info.generationTokenCount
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
                        id: "call_mlx_\(capturedCalls.count + 1)",
                        name: call.function.name,
                        argumentsJSON: argsJSON
                    ))
                }
            }
            if cachePrompt {
                cacheBox.store(tokens: flatTokens ?? tokens.asArray(Int32.self), caches: activeCache)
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

    private func extractMessages(path: String, payload: [String: Any]) -> [RawChatMessage] {
        if path == "/v1/completions" {
            return [RawChatMessage(role: "user", content: (payload["prompt"] as? String) ?? "")]
        }
        if path == "/v1/responses" || path == "/v1/responses/input_tokens" {
            var list: [RawChatMessage] = []
            if let instructions = payload["instructions"] as? String, !instructions.isEmpty {
                list.append(RawChatMessage(role: "system", content: instructions))
            }
            if let inputStr = payload["input"] as? String {
                list.append(RawChatMessage(role: "user", content: inputStr))
            } else if let inputArr = payload["input"] as? [[String: Any]] {
                list.append(contentsOf: parseRawMessages(inputArr))
            }
            return list
        }
        var list = parseRawMessages((payload["messages"] as? [[String: Any]]) ?? [])
        if (path == "/v1/messages" || path == "/v1/messages/count_tokens"),
           let sys = payload["system"] as? String, !sys.isEmpty {
            list.insert(RawChatMessage(role: "system", content: sys), at: 0)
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
            let messages = extractMessages(path: path, payload: payload)
            let tools = normalizeToolSpecs(payload["tools"] as? [[String: Any]])
            do {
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
            let messages = extractMessages(path: path, payload: payload)
            let tools = normalizeToolSpecs(payload["tools"] as? [[String: Any]])
            let start: @Sendable (Int) async -> Void = { count in
                await self.startStream(path: path, promptTokens: count, on: connection)
            }

            do {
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
