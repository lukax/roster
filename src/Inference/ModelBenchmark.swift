import Darwin
import Foundation

extension ModelBenchmarkResult.Config {
    static func publisherDefaults(id: String) -> String? {
        let (ok, text) = control("sampling-defaults", LocalModel(id: id, name: id, logPath: ""))
        return ok && text.split(separator: " ").count == 4 ? text : nil
    }
}

enum ModelBenchmark {
    @MainActor private static var activeRuns = 0
    @MainActor static var isMeasuring: Bool { activeRuns > 0 }
    private static let prompt = """
    Summarize the key engineering principles of reliable local inference servers on Apple Silicon: \
    memory admission, unified memory pressure, KV cache sizing, loopback isolation, atomic file updates, \
    streaming Server-Sent Events, and deterministic error reporting. Provide a concise numbered list.
    """

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct ServerError: LocalizedError {
        let code: Int
        var errorDescription: String? { "Server returned HTTP \(code)." }
        var unsupportedProbe: Bool { code == 400 || code == 422 || code == 501 }
    }

    struct Worker: Equatable, Sendable {
        let config: ModelBenchmarkResult.Config
        let port: Int, pid: Int

        // Submitted settings, not preferences that may have changed since launch.
        static func inspect(id: String, path: String, port: Int, pid: Int) -> Self? {
            guard let pid32 = Int32(exactly: pid), pid32 > 0 else { return nil }
            var info = proc_bsdinfo()
            let length = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid32, PROC_PIDTBSDINFO, 0, &info, length) == length else { return nil }
            var mib = [CTL_KERN, KERN_PROCARGS2, pid32], size = 0
            let header = MemoryLayout<Int32>.size
            guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > header, size <= 1 << 20 else { return nil }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > header,
                  let end = bytes[header..<size].firstIndex(of: 0) else { return nil }
            let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
            guard argc > 1 else { return nil }
            var i = end
            while i < size, bytes[i] == 0 { i += 1 }
            let args = bytes[i..<size].split(separator: 0, maxSplits: argc, omittingEmptySubsequences: false)
                .prefix(argc).map { String(decoding: $0, as: UTF8.self) }
            func value(_ key: String) -> String? {
                guard let index = args.firstIndex(of: key), index + 1 < args.count else { return nil }
                return args[index + 1]
            }
            guard args.count == argc, let first = args.first, value("--model") == path,
                  value("--port").flatMap(Int.init) == port, let pool = value("--ctx-size").flatMap(Int.init), pool > 0 else { return nil }
            let backend: String, slots: Int, kv: String, mtp: Bool?
            var speculation: SpeculationStrategy?
            switch (first as NSString).lastPathComponent {
            case "mlx-worker":
                backend = "mlx"; slots = 1; mtp = nil
                switch value("--kv-bits") { case "4": kv = "q4"; case "8": kv = "q8"; case "16": kv = "f16"; default: return nil }
            case "splash-worker":
                // A worker registered before lanes existed has no --parallel and serves one request.
                guard SplashContextPreference.options.contains(pool), value("--package") == path + ".splash",
                      let n = Int(value("--parallel") ?? "1"),
                      ParallelSlotsPreference.options.contains(n) || n == SplashContextPreference.rotationLanes else { return nil }
                backend = "splash"; slots = n; kv = "bf16"; mtp = false
            case "llama-server":
                switch value("--gpu-layers") { case "0": backend = "cpu"; case "all": backend = "metal"; default: return nil }
                guard let n = value("--parallel").flatMap(Int.init), ParallelSlotsPreference.options.contains(n),
                      value("--cache-type-k") == value("--cache-type-v") else { return nil }
                slots = n
                switch value("--cache-type-k") { case nil, "f16": kv = "f16"; case "q4_0": kv = "q4"; case "q8_0": kv = "q8"; default: return nil }
                mtp = value("--spec-type")?.split(separator: ",").contains("draft-mtp") ?? false
                if let method = value("--spec-type") {
                    switch method {
                    case "none": speculation = .off
                    case "draft-mtp,ngram-simple":
                        switch value("--spec-draft-n-max") {
                        case "1": speculation = .mtp1
                        case "2": speculation = .mtp2
                        default: return nil
                        }
                    case "ngram-simple,draft-dflash2":
                        switch (value("--spec-draft-n-max"), value("--spec-draft-sampling"), value("--spec-draft-p-min")) {
                        case ("7", nil, "0.4"): speculation = .dflash2Code
                        case (nil, "probabilistic", nil): speculation = .dflash2Prob
                        case (nil, nil, "0.4"): speculation = .dflash2
                        default: return nil
                        }
                    default:
                        guard let known = SpeculationStrategy(rawValue: method) else { return nil }
                        speculation = known
                    }
                }
            default: return nil
            }
            let sample = ["--temp", "--top-p", "--min-p", "--repeat-penalty"].compactMap(value)
            let budget = value("--reasoning-budget")
            guard sample.isEmpty || sample.count == 4,
                  budget == nil || budget.flatMap(Int.init) != nil else { return nil }
            let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
            guard pool % slots == 0, let artifact = Hub.benchmarkIdentity(path: path, mlx: backend == "mlx",
                    draft: value("--model-draft"), projector: value("--mmproj"), unchangedSince: started) else { return nil }
            // llama.cpp divides its pool among the slots; every Splash lane may hold the whole window.
            return Self(config: .init(modelID: id, artifact: artifact, backend: backend, contextTokens: backend == "splash" ? pool : pool / slots,
                                      kvCache: kv, parallelSlots: slots, draftPath: value(backend == "splash" ? "--package" : "--model-draft"), mtp: mtp,
                                      generation: "\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)",
                                      speculation: speculation?.rawValue,
                                      sampling: sample.isEmpty ? nil : sample.joined(separator: " "),
                                      reasoningBudget: budget.flatMap(Int.init)), port: port, pid: pid)
        }

        // Do not send another probe to a port whose worker has been replaced.
        func checkGeneration() throws {
            try Task.checkCancellation()
            var info = proc_bsdinfo()
            let length = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(Int32(pid), PROC_PIDTBSDINFO, 0, &info, length) == length,
                  config.generation == "\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)" else {
                throw Failure(message: "The model changed during measurement.")
            }
        }
    }

    enum Phase: String, Sendable {
        case speed = "Measuring speed…"
        case toolCalling = "Checking tool calls…"
        case codeEditing = "Checking code edits…"
        case structuredJSON = "Checking JSON output…"
    }

    @MainActor static func run(model: PanelModel) async throws -> ModelBenchmarkResult {
        try await measure(model: model)
    }

    @MainActor static func runSuite(model: PanelModel, onPhase: @escaping @MainActor (Phase) -> Void) async throws -> ModelBenchmarkResult {
        try await measure(model: model, agentPhase: onPhase)
    }

    @MainActor static func optimize(model: PanelModel, onPhase: @escaping @MainActor (String) -> Void) async throws -> ModelBenchmarkResult {
        try await measure(model: model, agentPhase: { onPhase($0.rawValue) }, optimizationPhase: onPhase)
    }

    @MainActor private static func inspect(_ model: PanelModel) async throws -> Worker {
        try Task.checkCancellation()
        guard let path = model.weightsPath else { throw Failure(message: "Model weights are unavailable.") }
        let port = model.port, pid = model.workerPID, id = model.id
        let worker = await Task.detached(priority: .utility) { () -> Worker? in
            let entry = LocalModel(id: id, name: id, logPath: "")
            let (ok, text) = control("inspect", entry)
            let fields = text.split(separator: " ", maxSplits: 2)
            guard ok, fields.count == 3, Int(fields[0]) == pid, Int(fields[1]) == port,
                  fields[2] == "ready" || fields[2] == "sleeping" else { return nil }
            return Worker.inspect(id: id, path: path, port: port, pid: pid)
        }.value
        try Task.checkCancellation()
        guard let worker else { throw Failure(message: "Cannot verify the running model and its settings.") }
        return worker
    }

    @MainActor private static func measure(model: PanelModel, agentPhase: (@MainActor (Phase) -> Void)? = nil,
                                           optimizationPhase: (@MainActor (String) -> Void)? = nil) async throws -> ModelBenchmarkResult {
        activeRuns += 1
        defer { activeRuns -= 1 }
        agentPhase?(.speed)
        let worker = try await inspect(model)
        let client = try Client(worker)
        defer { client.session.invalidateAndCancel() }
        let sampler = optimizationPhase == nil ? nil : Task.detached(priority: .utility) { await sampleRSS(worker) }
        defer { sampler?.cancel() }

        let speed = try await client.metrics(prompt, limit: 96)
        guard let timings = speed.timings,
              let prefill = timings.prompt_per_second, let decode = timings.predicted_per_second,
              prefill.isFinite, decode.isFinite, prefill > 0, decode > 0,
              let promptN = timings.prompt_n, let predictedN = timings.predicted_n, promptN > 0, predictedN > 0 else {
            throw Failure(message: "Server did not return separate prompt and output timing metrics.")
        }
        var config = worker.config
        if config.backend == "mlx" {
            guard let mtp = timings.roster_mtp_enabled else {
                throw Failure(message: "This MLX worker did not report its MTP setting.")
            }
            config.mtp = mtp
        }
        let rss = config.backend == "splash" ? nil : residentGiB(pid: Int32(worker.pid))
        var result = ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: prefill, decodeTokPerSec: decode,
                                          rssGiB: rss, promptTokens: promptN, predictedTokens: predictedN, config: config)
        if let agentPhase {
            let (readiness, tool) = try await runAgentProbes(client: client, onPhase: agentPhase)
            result.agentReadiness = readiness
            if let optimizationPhase {
                var metrics = ModelBenchmarkResult.Optimization(speculativeAcceptance: speed.acceptance, toolCall: tool)
                optimizationPhase("Measuring first text and prompt reuse…")
                // A fresh common prefix avoids reusing an earlier run. Drain the first
                // stream before replaying it, so the worker can commit its cache.
                let text = "Trial \(UUID().uuidString). " + prompt
                let request = try client.request(text, limit: 16, stream: true)
                if let cold = try await client.stream(request) {
                    metrics.ttftMS = cold.firstTextMS
                    if let warm = try await client.stream(request) {
                        metrics.warmTTFTMS = warm.firstTextMS
                        metrics.cachedTokens = warm.cachedTokens
                        metrics.cachePromptTokens = warm.promptTokens
                    }
                }

                if config.parallelSlots > 1, model.capabilities.slots != 1 {
                    optimizationPhase("Comparing serial and concurrent requests…")
                    let rates = try await client.throughput()
                    metrics.serialTokPerSec = rates.serial
                    metrics.concurrentTokPerSec = rates.concurrent
                }
                if model.capabilities.thinking != false, config.reasoningBudget != 0, model.submittedReasoningBudget != .off {
                    optimizationPhase("Checking reasoning usage…")
                    // Only send a positive switch when the template supports it.
                    // Otherwise leave the submitted policy alone.
                    do {
                        let report = try await client.metrics("What is the smallest multiple of 17 larger than 500? Reply with the number.",
                                                              limit: 96, thinking: model.capabilities.thinking)
                        if let reasoning = report.reasoningTokens {
                            metrics.reasoningTokens = reasoning
                            metrics.reasoningTotalTokens = report.outputTokens
                        }
                    } catch let failure as ServerError where failure.unsupportedProbe {
                        // Older workers may not implement the template's switch.
                    }
                }
                sampler?.cancel()
                metrics.peakRSSGiB = await sampler?.value
                result.optimization = metrics
            }
        }
        guard try await inspect(model) == worker else {
            throw Failure(message: "Cannot attribute these timings to the same running model.")
        }
        return result
    }

    // Decode only numeric worker telemetry. No generated text or reasoning is
    // part of this type, the persisted result or any error description.
    struct Report: Decodable {
        struct Timings: Decodable {
            let prompt_n, predicted_n, cache_n, draft_n, draft_n_accepted, reasoning_n: Int?
            let prompt_per_second, predicted_per_second: Double?
            let roster_mtp_enabled: Bool?
        }
        struct Usage: Decodable {
            struct Input: Decodable { let cached_tokens: Int? }
            struct Output: Decodable { let reasoning_tokens: Int? }
            let prompt_tokens, completion_tokens, reasoning_tokens: Int?
            let prompt_tokens_details: Input?
            let completion_tokens_details: Output?
        }
        let timings: Timings?
        let usage: Usage?

        var acceptance: Double? {
            guard let proposed = timings?.draft_n, proposed > 0,
                  let accepted = timings?.draft_n_accepted, (0...proposed).contains(accepted) else { return nil }
            return Double(accepted) / Double(proposed)
        }

        var outputTokens: Int? {
            guard let count = usage?.completion_tokens ?? timings?.predicted_n, count > 0 else { return nil }
            return count
        }

        var reasoningTokens: Int? {
            guard let n = usage?.completion_tokens_details?.reasoning_tokens ?? usage?.reasoning_tokens ?? timings?.reasoning_n,
                  n >= 0, n <= (usage?.completion_tokens ?? timings?.predicted_n ?? Int.max) else { return nil }
            return n
        }
    }

    struct StreamReport {
        private struct Chunk: Decodable {
            struct Choice: Decodable {
                struct Delta: Decodable { let content: String? }
                let delta: Delta?
            }
            let choices: [Choice]?
            let timings: Report.Timings?
            let usage: Report.Usage?
        }

        private(set) var firstTextMS: Double?
        private(set) var promptTokens: Int?
        private var cache: Int?
        var cachedTokens: Int? {
            guard let cache, cache >= 0, cache <= (promptTokens ?? Int.max) else { return nil }
            return cache
        }

        mutating func consume(_ data: Data, elapsedMS: Double, decoder: JSONDecoder) {
            guard let chunk = try? decoder.decode(Chunk.self, from: data) else { return }
            if firstTextMS == nil, chunk.choices?.first?.delta?.content?.isEmpty == false {
                firstTextMS = elapsedMS
            }
            // llama.cpp prompt_n may exclude reused tokens. Only usage supplies
            // an unambiguous total; it can arrive after the final timings event.
            if let n = chunk.usage?.prompt_tokens, n > 0 { promptTokens = n }
            cache = chunk.usage?.prompt_tokens_details?.cached_tokens ?? chunk.timings?.cache_n ?? cache
        }
    }

    private struct Client: Sendable {
        let worker: Worker
        let url: URL
        let session: URLSession

        init(_ worker: Worker) throws {
            guard (1...65535).contains(worker.port),
                  let url = URL(string: "http://127.0.0.1:\(worker.port)/v1/chat/completions") else {
                throw Failure(message: "Invalid model endpoint.")
            }
            self.worker = worker
            self.url = url
            session = LoopbackHTTP.session(timeout: 120)
        }

        func request(_ text: String, limit: Int, stream: Bool = false, thinking: Bool? = false,
                     tools: [[String: Any]]? = nil) throws -> URLRequest {
            var body: [String: Any] = [
                "messages": [["role": "user", "content": text]], "max_tokens": limit,
                "temperature": 0, "stream": stream, "cache_prompt": stream
            ]
            if stream { body["stream_options"] = ["include_usage": true] }
            if let thinking {
                body["enable_thinking"] = thinking
                body["chat_template_kwargs"] = ["enable_thinking": thinking]
            }
            if let tools {
                body["tools"] = tools
                body["tool_choice"] = "auto"
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            return request
        }

        func send(_ request: URLRequest) async throws -> Data {
            try worker.checkGeneration()
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw ServerError(code: code) }
            return data
        }

        func metrics(_ text: String, limit: Int, thinking: Bool? = false) async throws -> Report {
            let data = try await send(request(text, limit: limit, thinking: thinking))
            guard let report = try? JSONDecoder().decode(Report.self, from: data) else {
                throw Failure(message: "The model returned invalid timing data.")
            }
            return report
        }

        func stream(_ request: URLRequest) async throws -> StreamReport? {
            try worker.checkGeneration()
            var report = StreamReport()
            let decoder = JSONDecoder()
            let start = ProcessInfo.processInfo.systemUptime
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code != 200 {
                let error = ServerError(code: code)
                if error.unsupportedProbe { return nil }
                throw error
            }
            return try await withTaskCancellationHandler {
                for try await line in bytes.lines where line.hasPrefix("data:") {
                    let data = line.dropFirst(5).drop(while: { $0 == " " })
                    if data == "[DONE]" { return report }
                    let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
                    report.consume(Data(data.utf8), elapsedMS: elapsed, decoder: decoder)
                }
                return nil // Incomplete streams aren't evidence.
            } onCancel: { bytes.task.cancel() }
        }

        private struct Trial {
            let start: Double, end: Double
            let count: Int?
        }

        private func trial(_ request: URLRequest) async throws -> Trial {
            let start = ProcessInfo.processInfo.systemUptime
            let data = try await send(request)
            let end = ProcessInfo.processInfo.systemUptime
            let report = try? JSONDecoder().decode(Report.self, from: data)
            return Trial(start: start, end: end, count: report?.outputTokens)
        }

        // Use the same two uncached requests and *wall time*, not the sum or
        // average of per-worker decode rates (which would count overlap twice).
        func throughput() async throws -> (serial: Double?, concurrent: Double?) {
            let a = try request("List the first ten prime numbers, one per line.", limit: 32)
            let b = try request("List the first ten square numbers, one per line.", limit: 32)
            let first = try await trial(a)
            let second = try await trial(b)
            async let left = trial(a)
            async let right = trial(b)
            let (x, y) = try await (left, right)
            let wall = max(x.end, y.end) - min(x.start, y.start)
            guard let nx = x.count, let ny = y.count, max(x.start, y.start) < min(x.end, y.end) else { return (nil, nil) }
            let tokens = Double(nx) + Double(ny)
            let serial = (first.end - first.start) + (second.end - second.start)
            let matched = first.count == nx && second.count == ny && serial > 0
            return (matched ? tokens / serial : nil, tokens / wall)
        }
    }

    static func isValidStrictJSONProbe(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{", trimmed.last == "}",
              let obj = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)) as? [String: Any],
              (obj["ok"] as? Bool) == true,
              (obj["count"] as? NSNumber)?.intValue == 3 else {
            return false
        }
        return true
    }

    @MainActor static func runAgentCheck(model: PanelModel, onPhase: (@MainActor (Phase) -> Void)? = nil) async throws -> ModelBenchmarkResult.AgentReadiness {
        activeRuns += 1
        defer { activeRuns -= 1 }
        let worker = try await inspect(model)
        let client = try Client(worker)
        defer { client.session.invalidateAndCancel() }
        let (readiness, _) = try await runAgentProbes(client: client, onPhase: onPhase)
        guard try await inspect(model) == worker else { throw Failure(message: "The model changed during measurement.") }
        return readiness
    }

    static func toolCall(_ data: Data) -> ModelBenchmarkResult.Optimization.ToolCall {
        func valid(_ data: Data) -> Bool {
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let msg = choices.first?["message"] as? [String: Any],
                  let calls = msg["tool_calls"] as? [[String: Any]], calls.count == 1, let call = calls.first,
                  call["type"] as? String == "function", (call["id"] as? String)?.isEmpty == false,
                  let fn = call["function"] as? [String: Any],
                  fn["name"] as? String == "get_line_count",
                  let rawArgs = fn["arguments"] as? String,
                  rawArgs.range(of: #",\s*[\]}]"#, options: .regularExpression) == nil,
                  let args = try? JSONSerialization.jsonObject(with: Data(rawArgs.utf8)) as? [String: Any] else { return false }
            return args["path"] as? String == "README.md"
        }
        if valid(data) { return .native }
        let repair = LocalModelRouter.repairChatResponse(data, hadTools: true, repairEnabled: true)
        return repair.repaired > 0 && valid(repair.data) ? .repaired : .failed
    }

    @MainActor private static func runAgentProbes(client: Client, onPhase: (@MainActor (Phase) -> Void)?) async throws
        -> (ModelBenchmarkResult.AgentReadiness, ModelBenchmarkResult.Optimization.ToolCall) {
        onPhase?(.toolCalling)
        let toolRequest = try client.request("Call get_line_count for path README.md.", limit: 96, tools: [[
            "type": "function",
            "function": [
                "name": "get_line_count",
                "description": "Count lines in a file.",
                "parameters": [
                    "type": "object",
                    "properties": ["path": ["type": "string"]],
                    "required": ["path"]
                ]
            ]
        ]])
        let tool: ModelBenchmarkResult.Optimization.ToolCall
        do { tool = toolCall(try await client.send(toolRequest)) }
        catch let failure as ServerError where failure.unsupportedProbe { tool = .unavailable }

        try Task.checkCancellation()
        onPhase?(.codeEditing)
        let editData = try await client.send(client.request("Fix the bug in `def double(n): return n + 1` so it returns `n * 2`. Reply with only the Python function.", limit: 64))
        let edit = content(editData)
        let editValid = edit.contains("def double") && (edit.contains("n * 2") || edit.contains("2 * n"))

        try Task.checkCancellation()
        onPhase?(.structuredJSON)
        let jsonData = try await client.send(client.request("Reply with valid JSON only, no markdown or explanation: {\"ok\": true, \"count\": 3}", limit: 48))
        return (.make(toolCallValid: tool == .native || tool == .repaired, editAdherence: editValid,
                      jsonAdherence: isValidStrictJSONProbe(content(jsonData))), tool)
    }

    private static func content(_ data: Data) -> String {
        struct Reply: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message
            }
            let choices: [Choice]
        }
        return (try? JSONDecoder().decode(Reply.self, from: data))?.choices.first?.message.content ?? ""
    }

    private static func sampleRSS(_ worker: Worker) async -> Double? {
        var peak: Double?
        let pid = Int32(worker.pid)
        repeat {
            if var rss = residentGiB(pid: pid) {
                // Splash has one sandboxed engine child which owns the weights.
                // Never label its small HTTP host alone as the worker's peak.
                if worker.config.backend == "splash" {
                    var child: pid_t = 0
                    if proc_listchildpids(pid, &child, Int32(MemoryLayout<pid_t>.size)) == 1,
                       let engine = residentGiB(pid: child) {
                        rss += engine
                    } else { rss = 0 }
                }
                if rss > 0 { peak = max(peak ?? 0, rss) }
            }
            try? await Task.sleep(for: .milliseconds(100))
        } while !Task.isCancelled
        return peak
    }

    private static func residentGiB(pid: Int32) -> Double? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard read == size, info.pti_resident_size > 0 else { return nil }
        return Double(info.pti_resident_size) / ModelFootprint.gib
    }
}
