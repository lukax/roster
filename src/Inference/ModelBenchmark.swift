import Darwin
import Foundation

struct ModelBenchmarkResult: Codable, Equatable, Sendable {
    struct Config: Equatable, Sendable {
        let contextTokens: Int?
        let kvCache: KVCacheQuantization
        let parallelSlots: Int
        let draftModelID: String?

        var kvQ8: Bool { kvCache == .q8 }

        init(contextTokens: Int?, kvCache: KVCacheQuantization, parallelSlots: Int, draftModelID: String?) {
            self.contextTokens = contextTokens
            self.kvCache = kvCache
            self.parallelSlots = parallelSlots
            self.draftModelID = draftModelID
        }

        init(contextTokens: Int?, kvQ8: Bool, parallelSlots: Int, draftModelID: String?) {
            self.init(contextTokens: contextTokens, kvCache: kvQ8 ? .q8 : .f16, parallelSlots: parallelSlots, draftModelID: draftModelID)
        }
    }

    let timestamp: Date
    let prefillTokPerSec: Double
    let decodeTokPerSec: Double
    let rssGiB: Double?
    let promptTokens: Int
    let predictedTokens: Int
    let contextTokens: Int?
    let kvQ8: Bool?
    let kvCache: String?
    let parallelSlots: Int?
    let draftModelID: String?

    init(timestamp: Date, prefillTokPerSec: Double, decodeTokPerSec: Double, rssGiB: Double?,
         promptTokens: Int, predictedTokens: Int, contextTokens: Int? = nil, kvQ8: Bool? = nil,
         kvCache: String? = nil, parallelSlots: Int? = nil, draftModelID: String? = nil) {
        self.timestamp = timestamp
        self.prefillTokPerSec = prefillTokPerSec
        self.decodeTokPerSec = decodeTokPerSec
        self.rssGiB = rssGiB
        self.promptTokens = promptTokens
        self.predictedTokens = predictedTokens
        self.contextTokens = contextTokens
        self.kvQ8 = kvQ8
        self.kvCache = kvCache
        self.parallelSlots = parallelSlots
        self.draftModelID = draftModelID
    }

    var resolvedKVCache: KVCacheQuantization {
        if let kvCache, let parsed = KVCacheQuantization(rawValue: kvCache) { return parsed }
        return (kvQ8 ?? false) ? .q8 : .f16
    }

    var isLegacyConfig: Bool {
        contextTokens == nil && kvQ8 == nil && kvCache == nil && parallelSlots == nil && draftModelID == nil
    }

    func matches(_ config: Config) -> Bool {
        if isLegacyConfig { return true }
        return contextTokens == config.contextTokens
            && resolvedKVCache == config.kvCache
            && (parallelSlots ?? 1) == config.parallelSlots
            && draftModelID == config.draftModelID
    }

    var configSummary: String? {
        var parts: [String] = []
        if let contextTokens { parts.append(ContextPreference.formatTokens(contextTokens)) }
        switch resolvedKVCache {
        case .q4: parts.append("Q4 KV")
        case .q8: parts.append("Q8 KV")
        case .f16: break
        }
        if let parallelSlots, parallelSlots > 1 { parts.append("\(parallelSlots) slots") }
        if draftModelID != nil { parts.append("draft") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var summary: String {
        let prefill = String(format: "%.0f", prefillTokPerSec)
        let decode = String(format: "%.1f", decodeTokPerSec)
        let rss = rssGiB.map { String(format: " · %.1f GiB RSS", $0) } ?? ""
        return "Prefill \(prefill) tok/s · Decode \(decode) tok/s\(rss)"
    }

    var shortDecode: String {
        String(format: "%.0f tok/s", decodeTokPerSec)
    }

    static func fileURL(id: String, controlRoot: URL) -> URL? {
        guard !id.isEmpty, id.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }) else { return nil }
        return controlRoot.appendingPathComponent("benchmarks", isDirectory: true).appendingPathComponent("\(id).json", isDirectory: false)
    }

    static func load(id: String, controlRoot: URL) -> ModelBenchmarkResult? {
        guard let url = fileURL(id: id, controlRoot: controlRoot) else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0, info.st_size <= 8192,
              let data = try? handle.read(upToCount: 8192) else { return nil }
        return try? JSONDecoder().decode(ModelBenchmarkResult.self, from: data)
    }

    static func save(_ result: ModelBenchmarkResult, id: String, controlRoot: URL) throws {
        guard let url = fileURL(id: id, controlRoot: controlRoot) else {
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
        let data = try JSONEncoder().encode(result)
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

    @MainActor static func run(port: Int, workerPID: Int, config: ModelBenchmarkResult.Config? = nil) async throws -> ModelBenchmarkResult {
        activeRuns += 1
        defer { activeRuns -= 1 }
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
            throw Failure(message: "Server did not return llama.cpp timing metrics.")
        }
        let promptN = (timings["prompt_n"] as? NSNumber)?.intValue ?? 0
        let predictedN = (timings["predicted_n"] as? NSNumber)?.intValue ?? 0
        let rss = workerPID > 0 ? residentGiB(pid: Int32(workerPID)) : nil
        return ModelBenchmarkResult(timestamp: Date(), prefillTokPerSec: prefill, decodeTokPerSec: decode,
                                    rssGiB: rss, promptTokens: promptN, predictedTokens: predictedN,
                                    contextTokens: config?.contextTokens, kvQ8: config?.kvCache == .q8,
                                    kvCache: config?.kvCache.rawValue,
                                    parallelSlots: config?.parallelSlots, draftModelID: config?.draftModelID)
    }

    private static func residentGiB(pid: Int32) -> Double? {
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size)
        guard read == size, info.pti_resident_size > 0 else { return nil }
        return Double(info.pti_resident_size) / ModelFootprint.gib
    }
}
