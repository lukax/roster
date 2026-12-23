import Darwin
import Foundation

struct ModelBenchmarkResult: Codable, Equatable, Sendable {
    // Configurations with unknown MTP policy (MLX chooses at runtime) may only
    // reuse a measurement from the same worker generation.
    struct Config: Codable, Equatable, Sendable {
        let modelID: String, artifact: String, backend: String
        var contextTokens: Int
        let kvCache: String, parallelSlots: Int, draftPath: String?
        var mtp: Bool?
        var generation: String?
        var speculation: String?
    }

    struct AgentReadiness: Codable, Equatable, Sendable {
        let toolCallValid: Bool
        let editAdherence: Bool
        var jsonAdherence: Bool? = nil
        let passedCount: Int
        let totalCount: Int
        let rating: String

        var checks: [(label: String, passed: Bool)] {
            var list: [(String, Bool)] = [
                ("Tool calls", toolCallValid),
                ("Code edits", editAdherence)
            ]
            if let jsonAdherence {
                list.append(("Strict JSON", jsonAdherence))
            }
            return list
        }

        static func make(toolCallValid: Bool, editAdherence: Bool, jsonAdherence: Bool) -> Self {
            let passed = (toolCallValid ? 1 : 0) + (editAdherence ? 1 : 0) + (jsonAdherence ? 1 : 0)
            let rating = passed == 3 ? "Agent Ready" : passed > 0 ? "Partial" : "Chat only"
            return Self(toolCallValid: toolCallValid, editAdherence: editAdherence, jsonAdherence: jsonAdherence,
                        passedCount: passed, totalCount: 3, rating: rating)
        }
    }

    let timestamp: Date
    let prefillTokPerSec: Double
    let decodeTokPerSec: Double
    let rssGiB: Double?
    let promptTokens: Int
    let predictedTokens: Int
    var config: Config?
    var agentReadiness: AgentReadiness? = nil

    func matches(_ candidate: Config) -> Bool {
        guard var measured = config, let mtp = measured.mtp,
              prefillTokPerSec.isFinite, prefillTokPerSec > 0,
              decodeTokPerSec.isFinite, decodeTokPerSec > 0, promptTokens > 0, predictedTokens > 0 else { return false }
        if candidate.mtp == nil {
            guard candidate.backend == "mlx", let generation = candidate.generation,
                  measured.generation == generation else { return false }
        }
        var expected = candidate
        expected.mtp = expected.mtp ?? mtp
        expected.generation = nil
        measured.generation = nil
        return expected == measured
    }

    var configSummary: String? {
        guard let c = config, let mtp = c.mtp else { return nil }
        if c.backend == "splash" {
            return "Splash Metal · \(ContextPreference.formatTokens(c.contextTokens)) · BF16 KV · \(c.parallelSlots) slot\(c.parallelSlots == 1 ? "" : "s") · DFlash2"
        }
        let backend = c.backend == "mlx" ? "MLX" : "llama.cpp \(c.backend == "cpu" ? "CPU" : "Metal")"
        let strategy = c.speculation.flatMap(SpeculationStrategy.init(rawValue:))?.label ?? "MTP \(mtp ? "on" : "off")"
        return "\(backend) · \(ContextPreference.formatTokens(c.contextTokens)) · \(c.kvCache.uppercased()) KV · \(c.parallelSlots) slot\(c.parallelSlots == 1 ? "" : "s") · \(strategy)"
    }

    var summary: String {
        let prefill = String(format: "%.0f", prefillTokPerSec)
        let decode = String(format: "%.1f", decodeTokPerSec)
        let rss = rssGiB.map { String(format: " · %.1f GiB RSS", $0) } ?? ""
        return "Prompt \(prefill) tok/s · Output \(decode) tok/s\(rss)"
    }

    var shortDecode: String {
        String(format: "%.0f output tok/s", decodeTokPerSec)
    }

    var compactDecode: String {
        String(format: "%.0f tok/s", decodeTokPerSec)
    }

    static func fileURL(id: String, controlRoot: URL) -> URL? {
        guard !id.isEmpty, id.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        return controlRoot.appendingPathComponent("benchmarks", isDirectory: true).appendingPathComponent("\(id).json", isDirectory: false)
    }

    static func load(id: String, controlRoot: URL) -> [ModelBenchmarkResult] {
        guard let url = fileURL(id: id, controlRoot: controlRoot) else { return [] }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0, info.st_size <= 131_072,
              let data = try? handle.read(upToCount: 131_072) else { return [] }
        // Old single-result files lack worker and model attribution.
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }

    static func save(_ result: ModelBenchmarkResult, id: String, controlRoot: URL) throws {
        guard let config = result.config, config.modelID == id, result.matches(config),
              let url = fileURL(id: id, controlRoot: controlRoot) else {
            throw ModelRuntimeProfileError.invalidIdentifier
        }
        let dir = url.deletingLastPathComponent()
        var st = stat()
        if (lstat(controlRoot.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK)
            || (lstat(dir.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK)
            || (lstat(url.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK) {
            throw ModelRuntimeProfileError.unsafeLocation
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let previous = load(id: id, controlRoot: controlRoot).lazy.filter { !$0.matches(config) }.prefix(15)
        let data = try JSONEncoder().encode([result] + previous)
        try data.write(to: url, options: .atomic)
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

    struct Worker: Equatable {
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
            let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6
            guard pool % slots == 0, let artifact = Hub.benchmarkIdentity(path: path, mlx: backend == "mlx",
                    draft: value("--model-draft"), projector: value("--mmproj"), unchangedSince: started) else { return nil }
            // llama.cpp divides its pool among the slots; every Splash lane may hold the whole window.
            return Self(config: .init(modelID: id, artifact: artifact, backend: backend, contextTokens: backend == "splash" ? pool : pool / slots,
                                      kvCache: kv, parallelSlots: slots, draftPath: value(backend == "splash" ? "--package" : "--model-draft"), mtp: mtp,
                                      generation: "\(pid):\(info.pbi_start_tvsec):\(info.pbi_start_tvusec)",
                                      speculation: speculation?.rawValue), port: port, pid: pid)
        }
    }

    enum Phase: String, Sendable {
        case speed = "Measuring speed…"
        case toolCalling = "Checking tool calls…"
        case codeEditing = "Checking code edits…"
        case structuredJSON = "Checking JSON output…"
    }

    @MainActor static func run(model: PanelModel) async throws -> ModelBenchmarkResult {
        activeRuns += 1
        defer { activeRuns -= 1 }
        return try await runSpeed(model: model)
    }

    @MainActor static func runSuite(model: PanelModel, onPhase: @escaping @MainActor (Phase) -> Void) async throws -> ModelBenchmarkResult {
        activeRuns += 1
        defer { activeRuns -= 1 }
        onPhase(.speed)
        var result = try await runSpeed(model: model)
        try Task.checkCancellation()
        result.agentReadiness = try await runAgentProbes(port: model.port, onPhase: onPhase)
        return result
    }

    @MainActor private static func runSpeed(model: PanelModel) async throws -> ModelBenchmarkResult {
        guard let path = model.weightsPath else { throw Failure(message: "Model weights are unavailable.") }
        let port = model.port, pid = model.workerPID, id = model.id
        @Sendable func inspect() async -> Worker? {
            await Task.detached(priority: .utility) {
                let entry = LocalModel(id: id, name: id, logPath: "")
                let (ok, text) = control("inspect", entry)
                let fields = text.split(separator: " ", maxSplits: 2)
                guard ok, fields.count == 3, Int(fields[0]) == pid, Int(fields[1]) == port,
                      fields[2] == "ready" || fields[2] == "sleeping" else { return nil }
                return Worker.inspect(id: id, path: path, port: port, pid: pid)
            }.value
        }
        guard let worker = await inspect() else { throw Failure(message: "Cannot verify the running model and its settings.") }
        guard (1...65535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else {
            throw Failure(message: "Invalid model endpoint.")
        }
        let payload: [String: Any] = [
            "messages": [["role": "user", "content": prompt]],
            "max_tokens": 96,
            "temperature": 0,
            "stream": false,
            "cache_prompt": false,
            "enable_thinking": false,
            "chat_template_kwargs": ["enable_thinking": false]
        ]
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let session = LoopbackHTTP.session(timeout: 120)
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            throw Failure(message: "Server returned HTTP \(code).")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let timings = json["timings"] as? [String: Any],
              let prefill = (timings["prompt_per_second"] as? NSNumber)?.doubleValue,
              let decode = (timings["predicted_per_second"] as? NSNumber)?.doubleValue,
              prefill.isFinite, decode.isFinite, prefill > 0, decode > 0 else {
            throw Failure(message: "Server did not return separate prompt and output timing metrics.")
        }
        let promptN = (timings["prompt_n"] as? NSNumber)?.intValue ?? 0
        let predictedN = (timings["predicted_n"] as? NSNumber)?.intValue ?? 0
        guard promptN > 0, predictedN > 0, await inspect() == worker else {
            throw Failure(message: "Cannot attribute these timings to the same running model.")
        }
        var config = worker.config
        if config.backend == "mlx" {
            guard let mtp = timings["roster_mtp_enabled"] as? Bool else {
                throw Failure(message: "This MLX worker did not report its MTP setting.")
            }
            config.mtp = mtp
        }
        // Splash owns the weights in its sandboxed child, not the HTTP process.
        let rss = config.backend == "splash" ? nil : residentGiB(pid: Int32(pid))
        return ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: prefill, decodeTokPerSec: decode,
                                    rssGiB: rss, promptTokens: promptN, predictedTokens: predictedN,
                                    config: config)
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
        return try await runAgentProbes(port: model.port, onPhase: onPhase)
    }

    @MainActor private static func runAgentProbes(port: Int, onPhase: (@MainActor (Phase) -> Void)?) async throws -> ModelBenchmarkResult.AgentReadiness {
        guard (1...65535).contains(port),
              let url = URL(string: "http://127.0.0.1:\(port)/v1/chat/completions") else {
            throw Failure(message: "Invalid model endpoint.")
        }
        let session = LoopbackHTTP.session(timeout: 60)
        defer { session.invalidateAndCancel() }

        func send(_ payload: [String: Any]) async throws -> Data {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: payload)
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                throw Failure(message: "Server returned HTTP \(code).")
            }
            return data
        }

        // Probe 1: structured tool-call schema adherence.
        onPhase?(.toolCalling)
        let toolPayload: [String: Any] = [
            "messages": [["role": "user", "content": "Call get_line_count for path README.md."]],
            "tools": [[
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
            ]],
            "tool_choice": "auto",
            "max_tokens": 96,
            "temperature": 0,
            "stream": false,
            "cache_prompt": false,
            "enable_thinking": false,
            "chat_template_kwargs": ["enable_thinking": false]
        ]
        let toolData = try await send(toolPayload)
        var toolValid = false
        let repaired = LocalModelRouter.repairChatResponse(toolData, hadTools: true, repairEnabled: true).data
        if let obj = try? JSONSerialization.jsonObject(with: repaired) as? [String: Any],
           let choices = obj["choices"] as? [[String: Any]],
           let msg = choices.first?["message"] as? [String: Any],
           let calls = msg["tool_calls"] as? [[String: Any]],
           let fn = calls.first?["function"] as? [String: Any],
           (fn["name"] as? String) == "get_line_count",
           let rawArgs = fn["arguments"] as? String,
           let parsed = try? JSONSerialization.jsonObject(with: Data(rawArgs.utf8)) as? [String: Any],
           let pathArg = parsed["path"] as? String,
           pathArg.contains("README.md") {
            toolValid = true
        }

        try Task.checkCancellation()

        // Probe 2: targeted code edit adherence.
        onPhase?(.codeEditing)
        let editPayload: [String: Any] = [
            "messages": [["role": "user", "content": "Fix the bug in `def double(n): return n + 1` so it returns `n * 2`. Reply with only the Python function."]],
            "max_tokens": 64,
            "temperature": 0,
            "stream": false,
            "cache_prompt": false,
            "enable_thinking": false,
            "chat_template_kwargs": ["enable_thinking": false]
        ]
        let editData = try await send(editPayload)
        var editValid = false
        if let obj = try? JSONSerialization.jsonObject(with: editData) as? [String: Any],
           let choices = obj["choices"] as? [[String: Any]],
           let msg = choices.first?["message"] as? [String: Any],
           let content = msg["content"] as? String {
            editValid = content.contains("def double") && (content.contains("n * 2") || content.contains("2 * n"))
        }

        try Task.checkCancellation()

        // Probe 3: strict JSON output without markdown fences or prose.
        onPhase?(.structuredJSON)
        let jsonPayload: [String: Any] = [
            "messages": [["role": "user", "content": "Reply with valid JSON only, no markdown or explanation: {\"ok\": true, \"count\": 3}"]],
            "max_tokens": 48,
            "temperature": 0,
            "stream": false,
            "cache_prompt": false,
            "enable_thinking": false,
            "chat_template_kwargs": ["enable_thinking": false]
        ]
        let jsonData = try await send(jsonPayload)
        var jsonValid = false
        if let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
           let choices = obj["choices"] as? [[String: Any]],
           let msg = choices.first?["message"] as? [String: Any],
           let content = msg["content"] as? String {
            jsonValid = isValidStrictJSONProbe(content)
        }

        return .make(toolCallValid: toolValid, editAdherence: editValid, jsonAdherence: jsonValid)
    }

    private static func residentGiB(pid: Int32) -> Double? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard read == size, info.pti_resident_size > 0 else { return nil }
        return Double(info.pti_resident_size) / ModelFootprint.gib
    }
}
