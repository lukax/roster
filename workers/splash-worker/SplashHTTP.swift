import Darwin
import Foundation

private func flag(_ value: Any?, _ fallback: Bool) throws -> Bool {
    guard let value else { return fallback }
    guard let n = value as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() else { throw SplashHTTPError(400, "Expected a boolean option") }
    return n.boolValue
}

private struct SplashRequest {
    let chat: SplashChat?, prompt: String?, stream: Bool, includeUsage: Bool, liveTimings: Bool, cachePrompt: Bool, thinking: Bool
    let preserveThinking: Bool? // nil leaves the template's own default
    let thinkingBudget: Int? // reasoning tokens before the engine closes it; -1 for no cap, nil for half the reply
    let fitToolResults: Bool
    let limit: Int
    var sampling = SplashSampling()

    init(_ body: SplashObject, path: String, alias: String, defaults: SplashSampling, hasVision: Bool) throws {
        sampling.temperature = defaults.temperature; sampling.topP = defaults.topP; sampling.topK = defaults.topK
        sampling.minP = defaults.minP; sampling.repetitionPenalty = defaults.repetitionPenalty
        let chatEndpoint = path != "/v1/completions"
        if let id = body["model"], id as? String != alias { throw SplashHTTPError(404, "Unknown model") }
        let common: Set<String> = ["model", "stream", "stream_options", "timings_per_token", "max_tokens", "max_completion_tokens", "n_predict", "cache_prompt", "temperature", "top_p", "top_k", "min_p", "seed", "presence_penalty", "frequency_penalty", "repeat_penalty", "n", "stop", "user", "enable_thinking", "reasoning_budget_tokens", "thinking_budget_tokens", "reasoning_effort", "chat_template_kwargs"]
        var extra: Set<String> = chatEndpoint ? ["messages", "tools", "tool_choice", "response_format", "preserve_thinking"] : ["prompt"]
        if path == "/v1/chat/completions" { extra.insert("roster_fit_tool_results") }
        guard body.keys.allSatisfy({ common.contains($0) || extra.contains($0) }) else { throw SplashHTTPError(400, "Unsupported completion option") }
        func number(_ key: String) throws -> NSNumber? {
            guard let raw = body[key] else { return nil }
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { throw SplashHTTPError(400, "Invalid \(key)") }
            return n
        }
        func integer(_ key: String) throws -> Int? {
            guard let n = try number(key) else { return nil }
            guard let i = Int(exactly: n) else { throw SplashHTTPError(400, "Invalid \(key)") }; return i
        }
        func scalar(_ key: String, _ range: ClosedRange<Float>, _ fallback: Float) throws -> Float {
            guard let n = try number(key) else { return fallback }; let f = n.floatValue
            guard range.contains(f) else { throw SplashHTTPError(400, "Invalid \(key)") }; return f
        }
        stream = try flag(body["stream"], false); cachePrompt = try flag(body["cache_prompt"], true)
        fitToolResults = try flag(body["roster_fit_tool_results"], false)
        liveTimings = try flag(body["timings_per_token"], false)
        let opts = body["stream_options"] as? SplashObject
        guard body["stream_options"] == nil || (opts != nil && opts!.keys.allSatisfy({ $0 == "include_usage" })) else { throw SplashHTTPError(400, "Invalid stream_options") }
        includeUsage = try flag(opts?["include_usage"], false)
        guard try (integer("n") ?? 1) == 1 else { throw SplashHTTPError(400, "Only one completion is supported") }
        guard body["stop"] == nil || body["stop"] is NSNull || (body["stop"] as? [String])?.isEmpty == true else { throw SplashHTTPError(400, "Custom stop sequences are not supported") }
        if let format = body["response_format"], (format as? SplashObject)?["type"] as? String != "text" { throw SplashHTTPError(400, "Only text responses are supported") }
        limit = try integer("n_predict") ?? integer("max_completion_tokens") ?? integer("max_tokens") ?? 2048
        guard limit > 0 else { throw SplashHTTPError(400, "Expected a positive output token limit") }
        sampling.temperature = try scalar("temperature", 0...Float.greatestFiniteMagnitude, sampling.temperature)
        guard sampling.temperature == 0 || sampling.temperature >= Float.leastNormalMagnitude else { throw SplashHTTPError(400, "Invalid temperature") }
        sampling.topP = try scalar("top_p", Float.leastNonzeroMagnitude...1, sampling.topP); sampling.minP = try scalar("min_p", 0...1, sampling.minP)
        sampling.presencePenalty = try scalar("presence_penalty", -2...2, sampling.presencePenalty)
        sampling.frequencyPenalty = try scalar("frequency_penalty", -2...2, sampling.frequencyPenalty)
        sampling.repetitionPenalty = try scalar("repeat_penalty", Float.leastNormalMagnitude...Float.greatestFiniteMagnitude, sampling.repetitionPenalty)
        sampling.topK = try integer("top_k") ?? sampling.topK
        guard (0...Int(Int32.max)).contains(sampling.topK) else { throw SplashHTTPError(400, "Invalid top_k") }
        if let n = try number("seed") { guard let seed = UInt64(exactly: n) else { throw SplashHTTPError(400, "Invalid seed") }; sampling.seed = seed }
        let kwargs = body["chat_template_kwargs"] as? SplashObject
        guard body["chat_template_kwargs"] == nil || (kwargs != nil && kwargs!.keys.allSatisfy({ $0 == "enable_thinking" || $0 == "preserve_thinking" })) else { throw SplashHTTPError(400, "Unsupported chat template option") }
        var preserve = [Bool]()
        for opt in [body["preserve_thinking"], kwargs?["preserve_thinking"]].compactMap({ $0 }) { preserve.append(try flag(opt, true)) }
        guard Set(preserve).count <= 1 else { throw SplashHTTPError(400, "Conflicting preserve_thinking options") }
        preserveThinking = preserve.first
        var modes = [Bool]()
        for opt in [body["enable_thinking"], kwargs?["enable_thinking"]].compactMap({ $0 }) { modes.append(try flag(opt, false)) }
        if let effort = body["reasoning_effort"] {
            guard let e = effort as? String, ["none", "off", "high"].contains(e) else { throw SplashHTTPError(400, "Supported reasoning efforts: off, high") }
            modes.append(e == "high")
        }
        var budgets = Set<Int>()
        for key in ["reasoning_budget_tokens", "thinking_budget_tokens"] {
            if let b = try integer(key) {
                guard b >= -1 else { throw SplashHTTPError(400, "Invalid \(key)") }
                if b == 0 { modes.append(false) } else { budgets.insert(b) }
            }
        }
        guard budgets.count <= 1 else { throw SplashHTTPError(400, "Conflicting thinking budgets") }
        thinkingBudget = budgets.first
        guard Set(modes).count <= 1 else { throw SplashHTTPError(400, "Conflicting thinking options") }
        thinking = modes.first ?? false
        if chatEndpoint { chat = try SplashChat(body, hasVision: hasVision); prompt = nil }
        else {
            guard let p = body["prompt"] as? String, !p.isEmpty, !thinking else { throw SplashHTTPError(400, "Expected a raw text prompt without chat thinking options") }
            chat = nil; prompt = p
        }
    }
}

// The serial receive queue never blocks on Metal or socket backpressure. Only the
// request thread writes, with a bounded wait for the kernel to accept each chunk.
private final class SplashPeer: @unchecked Sendable {
    let fd: Int32
    let reader: DispatchSourceRead
    var framer: WorkerHTTPFramer? = WorkerHTTPFramer() // receive queue only
    var cancelled: Bool { reader.isCancelled }
    private(set) var streaming = false // request thread only

    init(_ fd: Int32, queue: DispatchQueue) {
        self.fd = fd
        reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    }
    // A cancelled read source and an in-flight send can both still own this peer.
    // Do not let the descriptor number be reused until both release it.
    deinit { Darwin.close(fd) }
    func close() {
        reader.cancel()
        shutdown(fd, SHUT_RDWR)
    }
    func send(_ data: Data) throws {
        try data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                guard !cancelled else { throw CancellationError() }
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { close(); throw CancellationError() }
                sent += n
            }
        }
    }
    func json(_ status: Int, _ obj: SplashObject) throws {
        let body = try JSONSerialization.data(withJSONObject: obj, options: .withoutEscapingSlashes)
        let label = HTTPURLResponse.localizedString(forStatusCode: status)
        let header = "HTTP/1.1 \(status) \(label)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
        try send(Data(header.utf8) + body)
    }
    func startStream() throws {
        try send(Data("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n".utf8)); streaming = true
    }
    func event(_ obj: SplashObject, name: String? = nil) throws {
        var data = Data((name.map { "event: \($0)\n" } ?? "").utf8)
        data.append(contentsOf: "data: ".utf8); data.append(try JSONSerialization.data(withJSONObject: obj, options: .withoutEscapingSlashes)); data.append(contentsOf: "\n\n".utf8)
        try send(data)
    }
}

final class SplashHTTPServer: @unchecked Sendable {
    private let config: SplashConfig, lanes: SplashLanes, listener: DispatchSourceRead, sampling: SplashSampling
    private let queue = DispatchQueue(label: "local.roster.splash.http")
    private let vision = SplashVision()
    private var connections = 0 // receive queue only
    init(config: SplashConfig, lanes: SplashLanes, sampling: SplashSampling) throws {
        self.config = config; self.lanes = lanes; self.sampling = sampling
        // NWListener cannot reclaim llama.cpp's TIME_WAIT connections on macOS.
        // SO_REUSEADDR permits that handoff without sharing a live listening port.
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var reuse: Int32 = 1
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = config.port.bigEndian
        address.sin_addr.s_addr = INADDR_LOOPBACK.bigEndian
        let length = socklen_t(address.sin_len)
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout.size(ofValue: reuse))) == 0,
              withUnsafePointer(to: &address, { ptr in
                  ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, length) }
              }) == 0, listen(fd, SOMAXCONN) == 0 else {
            let failure = NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            Darwin.close(fd)
            throw failure
        }
        listener = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        listener.setCancelHandler { Darwin.close(fd) }
    }
    func start() {
        listener.setEventHandler { [self] in
            let fd = accept(Int32(listener.handle), nil, nil)
            guard fd >= 0 else { return }
            var wait = timeval(tv_sec: 15, tv_usec: 0)
            guard connections < SplashContextPreference.rotationResidents,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETFL, 0) == 0,
                  setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &wait, socklen_t(MemoryLayout.size(ofValue: wait))) == 0 else {
                Darwin.close(fd); return
            }
            connections += 1
            let peer = SplashPeer(fd, queue: queue)
            let timeout = DispatchWorkItem { [weak peer] in peer?.close() }
            queue.asyncAfter(deadline: .now() + 15, execute: timeout)
            peer.reader.setCancelHandler { self.connections -= 1; timeout.cancel() }
            peer.reader.setEventHandler { self.receive(peer, timeout: timeout) }
            peer.reader.resume()
        }
        listener.resume()
    }
    private func receive(_ peer: SplashPeer, timeout: DispatchWorkItem) {
        // After the one request, keep watching for disconnects during prefill/generation.
        guard let framer = peer.framer else { peer.close(); return }
        var chunk = Data(count: Int(min(max(peer.reader.data, 1), 64 * 1024)))
        let n = chunk.withUnsafeMutableBytes { recv(peer.fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        if n < 0 && (errno == EINTR || errno == EAGAIN) { return }
        guard n > 0 else { peer.close(); return }
        chunk.count = n
        do {
            guard let (head, body) = try framer.append(chunk) else { return }
            timeout.cancel()
            peer.framer = nil
            DispatchQueue.global(qos: .userInitiated).async { self.handle(head, body, peer) }
        } catch {
            timeout.cancel()
            peer.framer = nil
            DispatchQueue.global().async { try? peer.json(error.rawValue, ["error": ["message": error.message]]); peer.close() }
        }
    }
    private func handle(_ head: WorkerHTTPFramer.Head, _ body: Data, _ peer: SplashPeer) {
        defer { peer.close() }
        var adapter: SplashAgentAPI?
        do {
            if let host = head.headers["host"], !["127.0.0.1:\(config.port)", "localhost:\(config.port)"].contains(host.lowercased()) {
                throw SplashHTTPError(403, "Non-loopback Host header")
            }
            guard head.headers["origin"] == nil else { throw SplashHTTPError(403, "Browser origins are not supported") }
            switch (head.method, head.path) {
            case ("GET", "/health"):
                let ok = lanes.status.healthy; try peer.json(ok ? 200 : 503, ["status": ok ? "ok" : "unavailable"])
            case ("GET", "/props"):
                try peer.json(200, ["is_sleeping": lanes.status.sleeping, "modalities": ["vision": config.hasVision], "total_slots": config.lanes,
                                    "ui": false, "chat_template_caps": ["supports_tools": true, "supports_tool_calls": true, "supports_thinking": true],
                                    "default_generation_settings": ["n_ctx": config.context]])
            case ("GET", "/v1/models"):
                var capabilities = ["completion", "chat", "tools"]
                if config.hasVision { capabilities.append("vision") }
                let row: SplashObject = ["id": config.alias, "object": "model", "owned_by": "roster", "capabilities": capabilities, "meta": ["n_ctx": config.context, "total_slots": config.lanes]]
                try peer.json(200, ["object": "list", "data": [row], "models": [row]])
            case ("POST", "/roster/shutdown-if-sleeping"):
                guard let token = config.idleToken, !token.isEmpty, head.headers["x-roster-idle-token"] == token else { throw SplashHTTPError(403, "Invalid idle token") }
                guard lanes.shutdownIfSleeping() else { throw SplashHTTPError(409, "Worker is not sleeping") }
                defer { exit(0) }; try peer.json(200, ["status": "shutting_down"])
            case ("POST", _):
                adapter = SplashAgentAPI(path: head.path)
                guard adapter != nil || head.path == "/v1/chat/completions" || head.path == "/v1/completions" else { throw SplashHTTPError(404, "Unsupported endpoint") }
                guard let obj = try? JSONSerialization.jsonObject(with: body) as? SplashObject else { throw SplashHTTPError(400, "Expected a JSON object") }
                let req = try SplashRequest(adapter?.normalize(obj) ?? obj, path: head.path, alias: config.alias, defaults: sampling, hasVision: config.hasVision)
                try lanes.perform { engine in
                    try vision.withImages(req.chat?.imageURLs ?? [], cancelled: { peer.cancelled }) { images in
                        try generate(engine, req, peer, adapter, images)
                    }
                }
            default: throw SplashHTTPError(404, "Unsupported endpoint")
            }
        } catch {
            guard !peer.cancelled else { return }
            let err: SplashHTTPError
            if let failure = error as? SplashToolFailure {
                fputs("splash-worker: invalid tool call: \(failure.rawValue); rejected\n", stderr)
                err = failure.response
            } else {
                err = error as? SplashHTTPError ?? (error as? SplashRefusal)?.response ?? SplashHTTPError(503, "Splash inference failed")
            }
            guard peer.streaming else {
                try? peer.json(err.status, ["error": ["message": err.detail, "code": err.status]]); return
            }
            // The reply had begun, so the failure travels in it, as the endpoint's own error event.
            if let failure = adapter?.failure(status: err.status, message: err.detail) { try? peer.event(failure.1, name: failure.0) }
            else { try? peer.event(["error": ["message": err.detail, "type": err.status < 500 ? "invalid_request_error" : "server_error", "code": err.status]]) }
        }
    }

    private func generate(_ engine: SplashEngine, _ request: SplashRequest, _ peer: SplashPeer, _ adapter: SplashAgentAPI?, _ images: [SplashImage]) throws {
        guard !peer.cancelled else { throw CancellationError() }
        let prompt: SplashPrompt
        var toolResultByteCap: Int?
        // Fit, count, generate and correct the same expanded prompt. Each render can
        // move the images, but never needs to decode their pixels again.
        func render(_ messages: [SplashObject], thinking: Bool? = nil) throws -> SplashPrompt {
            guard !peer.cancelled else { throw CancellationError() }
            let template: SplashPrompt
            do { template = try engine.prepare(messages: messages, tools: request.chat?.tools ?? [], thinking: thinking ?? request.thinking, preserveThinking: request.preserveThinking) }
            catch { throw SplashHTTPError(400, "Chat history is incompatible with the model template") }
            return try template.expanding(images, pad: engine.imagePad)
        }
        if let chat = request.chat {
            var fitted = try render(chat.messages)
            let budget = config.context - min(request.limit, config.context / 2)
            if request.fitToolResults, fitted.tokens.count > budget {
                var evidence = SplashToolResults(chat.messages)
                if !evidence.isEmpty {
                    var low = SplashToolResults.marker.utf8.count, high = evidence.maxBytes - 1
                    guard low <= high else { throw SplashHTTPError(400, "Tool history cannot fit the requested context budget") }
                    evidence.apply(byteCap: low); fitted = try render(evidence.messages)
                    guard fitted.tokens.count <= budget else { throw SplashHTTPError(400, "Tool history cannot fit the requested context budget") }
                    // Only keep actual tokenized prompts that fit, including all template and marker tokens.
                    while low < high {
                        let cap = low + (high - low + 1) / 2
                        evidence.apply(byteCap: cap)
                        let candidate = try render(evidence.messages)
                        if candidate.tokens.count <= budget { fitted = candidate; low = cap }
                        else { high = cap - 1 }
                    }
                    toolResultByteCap = low
                }
            }
            prompt = fitted
        } else {
            let text = request.prompt!
            // Raw completions sometimes prefill the model's generation prompt themselves.
            let open = text.range(of: "<think>", options: .backwards), close = text.range(of: "</think>", options: .backwards)
            prompt = SplashPrompt(tokens: try engine.tokenize(text), startsThinking: open.map { o in close.map { $0.lowerBound < o.lowerBound } ?? true } ?? false)
        }
        let tokens = prompt.tokens, startsThinking = prompt.startsThinking
        if let adapter, adapter.countOnly { try peer.json(200, adapter.count(tokens.count)); return }
        guard !tokens.isEmpty, tokens.count < config.context else { throw SplashHTTPError(400, "Prompt does not fit the configured context") }
        let maxTokens = min(request.limit, config.context - tokens.count)
        let chat = request.chat != nil, id = (chat ? "chatcmpl-" : "cmpl-") + UUID().uuidString, created = Int(Date().timeIntervalSince1970)
        // Reasoning takes at most half the reply unless the client set its own budget, so an answer has room.
        let thinking = chat && startsThinking ? SplashThinking(
            budget: request.thinkingBudget.map { $0 < 0 ? maxTokens : min($0, maxTokens) } ?? max(1, maxTokens / 2),
            mayCallTools: request.chat?.schemas.isEmpty == false) : nil
        func envelope(_ choices: [SplashObject]) -> SplashObject {
            ["id": id, "model": config.alias, "created": created, "object": chat ? (request.stream ? "chat.completion.chunk" : "chat.completion") : "text_completion", "choices": choices]
        }
        func choice(_ text: String?, finish: String? = nil, role: Bool = false, reasoning: Bool = false) -> SplashObject {
            var result: SplashObject = ["index": 0, "finish_reason": finish as Any? ?? NSNull()]
            if chat {
                var delta: SplashObject = [:]; delta[reasoning ? "reasoning_content" : "content"] = text; if role { delta["role"] = "assistant" }; result["delta"] = delta
            } else { result["text"] = text ?? "" }; return result
        }
        func emit(_ frame: SplashObject) throws {
            if let adapter { for (name, event) in try adapter.chunk(frame) { try peer.event(event, name: name) } }
            else { try peer.event(frame) }
        }
        var content = "", thoughts = ""
        // A streaming reply is committed, with 200 and its opening events, only once the engine has
        // taken the request or has held it a second without a verdict. A request the engine refuses
        // at once, as one its memory cannot hold, is answered with an ordinary HTTP error instead.
        func begin() throws {
            guard request.stream, !peer.streaming else { return }
            try peer.startStream()
            if let adapter { for (name, event) in adapter.start(id: id, model: config.alias, promptTokens: tokens.count) { try peer.event(event, name: name) } }
            try emit(envelope([choice(nil, role: true)]))
        }
        // A chat reply's reasoning travels beside its content, as llama.cpp's reasoning_content does,
        // so a client can send it back with the turn. A raw completion has no such channel.
        func output(_ piece: String, reasoning: Bool = false) throws {
            guard !piece.isEmpty, chat || !reasoning else { return }
            if request.stream { try emit(envelope([choice(piece, reasoning: reasoning)])) }
            else if reasoning { thoughts += piece } else { content += piece }
        }
        let (stats, calls) = try SplashGeneration.run(prompt: prompt, limit: maxTokens, context: config.context,
            schemas: request.chat?.schemas, cancelled: { peer.cancelled }, correct: { correction in
                // Reuse the exact fitted history. Do not reintroduce oversized tool results or
                // feed rejected model output back as a user instruction.
                var messages = request.chat?.messages ?? []
                if let cap = toolResultByteCap {
                    var evidence = SplashToolResults(messages)
                    evidence.apply(byteCap: cap)
                    messages = evidence.messages
                }
                messages.append(["role": "user", "content": correction])
                return try render(messages, thinking: false)
            }, output: output) { turn in
                var lastProgress: UInt64?, firstBatch: Int?
                let prior = turn.previous
                return try engine.generate(turn.prompt, images: turn.prompt.images, maxTokens: turn.limit, sampling: request.sampling,
                    thinking: prior == nil ? thinking : nil, cachePrompt: request.cachePrompt,
                    cancelled: { peer.cancelled }, onAccepted: begin, onProgress: { n, micros in
                        if firstBatch == nil { firstBatch = n }
                        guard request.stream, request.liveTimings, n > firstBatch!, micros > 0,
                              lastProgress.map({ micros >= $0 && micros - $0 >= 100_000 }) ?? true else { return }
                        lastProgress = micros
                        let total = (prior?.generatedTokens ?? 0) + n
                        let decoded = total - (prior?.firstBatchTokens ?? 0) - firstBatch!
                        let elapsed = (prior?.decodeMS ?? 0) + Double(micros) / 1000
                        var chunk = envelope([])
                        chunk["timings"] = ["predicted_n": total, "predicted_per_second": Double(decoded) * 1000 / elapsed] as SplashObject
                        try emit(chunk)
                    }, onControl: turn.control, onText: turn.text)
            }
        let reason = calls.isEmpty ? stats.finishReason : "tool_calls"
        let usage = ["prompt_tokens": stats.promptTokens, "completion_tokens": stats.generatedTokens, "total_tokens": stats.promptTokens + stats.generatedTokens]
        var timings: SplashObject = ["prompt_n": stats.promptTokens, "cache_n": stats.cachedTokens, "cache_kv_n": stats.matchedTokens, "predicted_n": stats.generatedTokens,
                                    "prompt_ms": stats.promptMS, "predicted_ms": stats.decodeMS, "draft_n": stats.draftedTokens,
                                    "draft_n_accepted": stats.acceptedDraftTokens, "draft_cycles": stats.draftCycles,
                                    "deduplicated_n": stats.deduplicatedTokens, "wall_ms": stats.wallMS]
        if let toolResultByteCap { timings["roster_tool_result_byte_cap"] = toolResultByteCap }
        let decoded = stats.generatedTokens - stats.firstBatchTokens
        timings["decoded_after_first_batch"] = decoded
        if stats.decodeMS > 0 { timings["predicted_per_second"] = Double(decoded) * 1000 / stats.decodeMS }
        if stats.promptMS > 0 { timings["prompt_per_second"] = Double(stats.promptTokens - stats.cachedTokens) * 1000 / stats.promptMS }
        if request.stream {
            if !calls.isEmpty {
                let deltas = calls.enumerated().map { i, call in call.merging(["index": i]) { _, v in v } }
                try emit(envelope([["index": 0, "delta": ["tool_calls": deltas], "finish_reason": NSNull()]]))
            }
            var end = envelope([choice(nil, finish: reason)]); end["timings"] = timings; try emit(end)
            if request.includeUsage || adapter != nil { var u = envelope([]); u["usage"] = usage; try emit(u) }
            if adapter == nil { try peer.send(Data("data: [DONE]\n\n".utf8)) }
        } else {
            var c: SplashObject = ["index": 0, "finish_reason": reason]
            if chat {
                var msg: SplashObject = ["role": "assistant", "content": content.isEmpty && !calls.isEmpty ? NSNull() as Any : content]
                let reasoning = thoughts.trimmingCharacters(in: .whitespacesAndNewlines)
                if !reasoning.isEmpty { msg["reasoning_content"] = reasoning }
                if !calls.isEmpty { msg["tool_calls"] = calls }; c["message"] = msg
            } else { c["text"] = content }
            var result = envelope([c]); result["usage"] = usage; result["timings"] = timings; try peer.json(200, adapter?.complete(result) ?? result)
        }
    }
}

@main struct SplashWorkerMain {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args == ["--version"] { print("splash-worker 1.8.1 (Roster)"); return }
        if args == ["--help"] { print(SplashConfig.usage); return }
        do {
            let config = try SplashConfig(args), lanes = SplashLanes(config)
            signal(SIGPIPE, SIG_IGN)
            let signals = [SIGTERM, SIGINT].map { sig -> DispatchSourceSignal in
                signal(sig, SIG_IGN); let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
                src.setEventHandler { lanes.stop(); exit(0) }; src.resume(); return src
            }
            // Never advertise ready until native READY and vocab load.
            var sampling = try lanes.perform { $0.samplingDefaults }
            if let preset = config.sampling {
                sampling.temperature = preset.temperature; sampling.topP = preset.topP
                sampling.minP = preset.minP; sampling.repetitionPenalty = preset.repetitionPenalty
            }
            let server = try SplashHTTPServer(config: config, lanes: lanes, sampling: sampling); server.start()
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1)); timer.setEventHandler { lanes.checkIdle() }; timer.resume()
            withExtendedLifetime((server, signals, timer)) { dispatchMain() }
        } catch { fputs("splash-worker: \(error.localizedDescription)\n", stderr); exit(1) }
    }
}
