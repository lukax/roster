import Darwin
import Foundation
import MLX
import MLXLLM
import MLXLMCommon
import Network

// Loopback-only native MLX inference worker implementing Roster's ADR-0002 contract.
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
    var idleSwitchToken: String? = ProcessInfo.processInfo.environment["ROSTER_IDLE_SWITCH_TOKEN"]

    static func parse(_ args: [String]) -> WorkerConfig? {
        var cfg = WorkerConfig()
        var i = 1
        while i < args.count {
            let arg = args[i]
            switch arg {
            case "--help", "-h":
                print("""
                mlx-worker 1.0.0 (mlx-swift)
                Usage: mlx-worker --model DIR --port PORT [--alias NAME] [--host 127.0.0.1]
                                  [--ctx-size N] [--sleep-idle-seconds N]
                                  [--temp F] [--top-p F] [--min-p F] [--repeat-penalty F]
                                  [--reasoning-budget N] [--capabilities LIST]
                """)
                exit(0)
            case "--version":
                print("mlx-worker 1.0.0 (mlx-swift)")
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
                guard i + 1 < args.count, let n = Int(args[i + 1]), n >= 0 else { return nil }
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

actor MLXEngine {
    let config: WorkerConfig
    private var container: ModelContainer?
    private var sleeping = false
    private var activeRequests = 0
    private var lastActivity = ContinuousClock.now

    init(config: WorkerConfig) {
        self.config = config
    }

    var isSleeping: Bool { sleeping }

    func loadInitial() async throws {
        let dir = URL(fileURLWithPath: config.modelPath, isDirectory: true)
        let modelConfig = ModelConfiguration(directory: dir)
        container = try await LLMModelFactory.shared.loadContainer(configuration: modelConfig)
        sleeping = false
        lastActivity = .now
    }

    func ensureLoaded() async throws -> ModelContainer {
        lastActivity = .now
        if let container { return container }
        try await loadInitial()
        guard let container else { throw NSError(domain: "MLXWorker", code: 1, userInfo: [NSLocalizedDescriptionKey: "Failed to load MLX model"]) }
        return container
    }

    func checkIdleSleep() {
        guard config.sleepIdleSeconds > 0, activeRequests == 0, !sleeping, container != nil else { return }
        if ContinuousClock.now - lastActivity >= .seconds(config.sleepIdleSeconds) {
            container = nil
            Memory.clearCache()
            sleeping = true
        }
    }

    func canShutdownSleeping() -> Bool {
        sleeping && activeRequests == 0
    }

    struct GenerationStats: Sendable {
        let text: String
        let promptTokens: Int
        let predictedTokens: Int
        let promptTokPerSec: Double
        let decodeTokPerSec: Double
    }

    func generate(messages: [[String: Any]], maxTokens: Int, temperature: Float?, topP: Float?,
                  onChunk: (@Sendable (String) async -> Void)? = nil) async throws -> GenerationStats {
        activeRequests += 1
        defer {
            activeRequests -= 1
            lastActivity = .now
        }
        let model = try await ensureLoaded()
        let rawMessages: [(String, String)] = messages.compactMap { msg in
            guard let role = msg["role"] as? String else { return nil }
            let content: String
            if let str = msg["content"] as? String {
                content = str
            } else if let parts = msg["content"] as? [[String: Any]] {
                content = parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
            } else {
                return nil
            }
            return (role, content)
        }
        let params = GenerateParameters(
            maxTokens: maxTokens > 0 ? maxTokens : 2048,
            temperature: temperature ?? config.temp,
            topP: topP ?? config.topP,
            repetitionPenalty: config.repeatPenalty > 1.0 ? config.repeatPenalty : nil
        )
        return try await model.perform { context -> GenerationStats in
            let chatMessages: [Chat.Message] = rawMessages.map { role, content in
                switch role {
                case "system": return .system(content)
                case "assistant": return .assistant(content)
                default: return .user(content)
                }
            }
            let userInput = UserInput(chat: chatMessages)
            let startTime = ContinuousClock.now
            var firstTokenTime: ContinuousClock.Instant?
            var fullText = ""
            var promptTokens = 0
            var predictedTokens = 0
            var promptTPS = 0.0
            var decodeTPS = 0.0

            let lmInput = try await context.processor.prepare(input: userInput)
            let stream = try MLXLMCommon.generate(input: lmInput, parameters: params, context: context)
            for await event in stream {
                switch event {
                case .chunk(let piece):
                    if firstTokenTime == nil { firstTokenTime = .now }
                    fullText += piece
                    if let onChunk { await onChunk(piece) }
                case .info(let info):
                    promptTokens = info.promptTokenCount
                    predictedTokens = info.generationTokenCount
                    promptTPS = info.promptTokensPerSecond
                    decodeTPS = info.tokensPerSecond
                case .toolCall:
                    break
                }
            }
            if decodeTPS == 0, predictedTokens > 0, let firstTokenTime {
                let elapsed = Double((ContinuousClock.now - firstTokenTime).components.seconds)
                    + Double((ContinuousClock.now - firstTokenTime).components.attoseconds) / 1e18
                if elapsed > 0 { decodeTPS = Double(predictedTokens) / elapsed }
            }
            if promptTPS == 0, promptTokens > 0 {
                let elapsed = Double(((firstTokenTime ?? .now) - startTime).components.seconds)
                    + Double(((firstTokenTime ?? .now) - startTime).components.attoseconds) / 1e18
                if elapsed > 0 { promptTPS = Double(promptTokens) / elapsed }
            }
            return GenerationStats(text: fullText, promptTokens: promptTokens, predictedTokens: predictedTokens,
                                   promptTokPerSec: promptTPS, decodeTokPerSec: decodeTPS)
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
        receive(connection: connection, buffer: Data())
    }

    private func receive(connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, error == nil else { connection.cancel(); return }
            var current = buffer
            if let data { current.append(data) }
            let sep = Data("\r\n\r\n".utf8)
            if let range = current.range(of: sep) {
                let headerData = current[..<range.lowerBound]
                let bodyStart = range.upperBound
                let lines = String(decoding: headerData, as: UTF8.self).components(separatedBy: "\r\n")
                guard let first = lines.first else { connection.cancel(); return }
                let parts = first.split(separator: " ")
                guard parts.count >= 2 else { connection.cancel(); return }
                let method = String(parts[0]), path = String(parts[1])
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    if let idx = line.firstIndex(of: ":") {
                        headers[line[..<idx].lowercased()] = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                    }
                }
                let contentLength = Int(headers["content-length"] ?? "0") ?? 0
                if current.count - bodyStart >= contentLength {
                    let body = current[bodyStart..<(bodyStart + contentLength)]
                    Task { await self.dispatch(method: method, path: path, headers: headers, body: Data(body), connection: connection) }
                    return
                }
            }
            if isComplete { connection.cancel(); return }
            self.receive(connection: connection, buffer: current)
        }
    }

    private func send(_ data: Data, on connection: NWConnection) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            connection.send(content: data, completion: .contentProcessed { _ in cont.resume() })
        }
    }

    private func sendJSON(_ status: Int, _ object: [String: Any], on connection: NWConnection) async {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        let header = "HTTP/1.1 \(status) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        await send(Data(header.utf8) + body, on: connection)
        connection.cancel()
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
            if await engine.canShutdownSleeping() {
                await sendJSON(200, ["status": "shutting_down"], on: connection)
                exit(0)
            } else {
                await sendJSON(409, ["error": ["message": "Worker is awake"]], on: connection)
            }
            return
        }
        if method == "POST" && (path == "/v1/chat/completions" || path == "/v1/completions" || path == "/v1/messages") {
            guard let payload = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                await sendJSON(400, ["error": ["message": "Invalid JSON body"]], on: connection)
                return
            }
            let stream = (payload["stream"] as? Bool) ?? false
            let maxTokens = (payload["max_tokens"] as? Int) ?? (payload["max_completion_tokens"] as? Int) ?? 2048
            let temp = (payload["temperature"] as? NSNumber)?.floatValue
            let topP = (payload["top_p"] as? NSNumber)?.floatValue
            let messages: [[String: Any]]
            if path == "/v1/completions" {
                let prompt = (payload["prompt"] as? String) ?? ""
                messages = [["role": "user", "content": prompt]]
            } else {
                var list = (payload["messages"] as? [[String: Any]]) ?? []
                if path == "/v1/messages", let sys = payload["system"] as? String, !sys.isEmpty {
                    list.insert(["role": "system", "content": sys], at: 0)
                }
                messages = list
            }
            do {
                if stream && path == "/v1/chat/completions" {
                    let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
                    await send(Data(head.utf8), on: connection)
                    let alias = config.alias
                    let stats = try await engine.generate(messages: messages, maxTokens: maxTokens, temperature: temp, topP: topP) { piece in
                        let chunk: [String: Any] = [
                            "id": "chatcmpl-mlx",
                            "object": "chat.completion.chunk",
                            "model": alias,
                            "choices": [["index": 0, "delta": ["content": piece], "finish_reason": NSNull()]]
                        ]
                        if let encoded = try? JSONSerialization.data(withJSONObject: chunk) {
                            await self.send(Data("data: ".utf8) + encoded + Data("\n\n".utf8), on: connection)
                        }
                    }
                    let final: [String: Any] = [
                        "id": "chatcmpl-mlx",
                        "object": "chat.completion.chunk",
                        "model": alias,
                        "choices": [["index": 0, "delta": [:], "finish_reason": "stop"]],
                        "timings": [
                            "prompt_n": stats.promptTokens,
                            "predicted_n": stats.predictedTokens,
                            "prompt_per_second": stats.promptTokPerSec,
                            "predicted_per_second": stats.decodeTokPerSec,
                            "cache_n": 0
                        ]
                    ]
                    if let encoded = try? JSONSerialization.data(withJSONObject: final) {
                        await send(Data("data: ".utf8) + encoded + Data("\n\ndata: [DONE]\n\n".utf8), on: connection)
                    }
                    connection.cancel()
                    return
                }
                let stats = try await engine.generate(messages: messages, maxTokens: maxTokens, temperature: temp, topP: topP)
                let timings: [String: Any] = [
                    "prompt_n": stats.promptTokens,
                    "predicted_n": stats.predictedTokens,
                    "prompt_per_second": stats.promptTokPerSec,
                    "predicted_per_second": stats.decodeTokPerSec,
                    "cache_n": 0
                ]
                if path == "/v1/messages" {
                    await sendJSON(200, [
                        "id": "msg_mlx",
                        "type": "message",
                        "role": "assistant",
                        "model": config.alias,
                        "content": [["type": "text", "text": stats.text]],
                        "stop_reason": "end_turn",
                        "usage": ["input_tokens": stats.promptTokens, "output_tokens": stats.predictedTokens]
                    ], on: connection)
                } else if path == "/v1/completions" {
                    await sendJSON(200, [
                        "object": "text_completion",
                        "model": config.alias,
                        "choices": [["text": stats.text, "finish_reason": "stop"]],
                        "timings": timings
                    ], on: connection)
                } else {
                    await sendJSON(200, [
                        "id": "chatcmpl-mlx",
                        "object": "chat.completion",
                        "model": config.alias,
                        "choices": [["index": 0, "message": ["role": "assistant", "content": stats.text], "finish_reason": "stop"]],
                        "timings": timings
                    ], on: connection)
                }
            } catch {
                await sendJSON(500, ["error": ["message": error.localizedDescription]], on: connection)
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
            try await engine.loadInitial()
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
