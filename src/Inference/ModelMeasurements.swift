import CryptoKit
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
        var sampling: String?
        var reasoningBudget: Int?
        var fingerprint: String? = MeasuredStrategy.runtimeFingerprint

        mutating func resolveSettings(controlRoot: URL, publisher: @autoclosure () -> String?) {
            if let saved = SamplingPreset.override(id: modelID, controlRoot: controlRoot) {
                sampling = saved.parameters.map {
                    String(format: "%.2f %.2f %.2f %.2f", locale: Locale(identifier: "en_US_POSIX"),
                           $0.temp, $0.topP, $0.minP, $0.repeatPenalty)
                }
            } else {
                sampling = publisher()
            }
            guard backend == "metal" || backend == "cpu" else { return }
            switch ReasoningBudget.read(id: modelID, controlRoot: controlRoot) {
            case .off: reasoningBudget = 0
            case .unlimited: reasoningBudget = -1
            case .tokens(let count): reasoningBudget = count
            case .runtimeDefault: reasoningBudget = nil
            }
        }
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

    struct Optimization: Codable, Equatable, Sendable {
        enum ToolCall: String, Codable, Sendable { case native, repaired, failed, unavailable }

        var ttftMS: Double?
        var warmTTFTMS: Double?
        var cachedTokens: Int?
        var cachePromptTokens: Int?
        var serialTokPerSec: Double?
        var concurrentTokPerSec: Double?
        var reasoningTokens: Int?
        var reasoningTotalTokens: Int?
        var peakRSSGiB: Double?
        var speculativeAcceptance: Double?
        var toolCall: ToolCall

        var concurrencySpeedup: Double? {
            guard let serialTokPerSec, serialTokPerSec > 0, let concurrentTokPerSec, concurrentTokPerSec > 0 else { return nil }
            return concurrentTokPerSec / serialTokPerSec
        }

        var summary: String {
            var parts = [String]()
            if let ttftMS { parts.append(String(format: "First text %.0f ms", ttftMS)) }
            if let cachedTokens {
                let total = cachePromptTokens.map { "/\($0)" } ?? ""
                parts.append("\(cachedTokens)\(total) tokens cached")
                if cachedTokens > 0, let warmTTFTMS { parts.append(String(format: "Warm %.0f ms", warmTTFTMS)) }
            }
            if let concurrentTokPerSec {
                let gain = concurrencySpeedup.map { String(format: " (%.2f× serial)", $0) } ?? ""
                parts.append(String(format: "Two requests %.1f tok/s", concurrentTokPerSec) + gain)
            }
            if let reasoningTokens {
                let total = reasoningTotalTokens.map { "/\($0)" } ?? ""
                parts.append("\(reasoningTokens)\(total) reasoning tokens")
            }
            if let peakRSSGiB { parts.append(String(format: "Sampled peak %.1f GiB RSS", peakRSSGiB)) }
            if let speculativeAcceptance { parts.append(String(format: "%.1f%% draft acceptance", 100 * speculativeAcceptance)) }
            parts.append("Tool call: \(toolCall.rawValue)")
            return parts.joined(separator: " · ")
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
    var optimization: Optimization? = nil

    func matches(_ candidate: Config) -> Bool {
        guard var measured = config, let mtp = measured.mtp, measured.fingerprint?.isEmpty == false,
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

enum MeasuredStrategy {
    // Both the app and its admission helper see the same sealed resources,
    // including the worker binaries. An updated build invalidates old advice.
    static let runtimeFingerprint: String? = {
        func text(_ key: String) -> String? {
            var bytes = [CChar](repeating: 0, count: 256), count = bytes.count
            guard sysctlbyname(key, &bytes, &count, nil, 0) == 0, count > 1 else { return nil }
            return String(cString: bytes)
        }
        guard let chip = text("machdep.cpu.brand_string"), let hw = text("hw.model"), let os = text("kern.osversion"),
              let executable = Bundle.main.executableURL else { return nil }
        let contents = executable.deletingLastPathComponent().deletingLastPathComponent()
        let seal = contents.lastPathComponent == "Contents" ? contents.appendingPathComponent("_CodeSignature/CodeResources") : executable
        guard let data = try? Data(contentsOf: seal, options: .mappedIfSafe) else { return nil }
        return "v1:\(hw):\(chip):\(ProcessInfo.processInfo.physicalMemory):\(os):\(Data(SHA256.hash(data: data)).base64EncodedString())"
    }()

    static func backendKey(_ artifact: String) -> String? {
        runtimeFingerprint.map { Data(SHA256.hash(data: Data("\($0):\(artifact)".utf8))).base64EncodedString() }
    }

    static func artifact(_ files: [URL], unchangedSince started: Double? = nil) -> String? {
        var hash = SHA256()
        for file in files {
            var s = stat()
            guard lstat(file.path, &s) == 0, s.st_mode & S_IFMT == S_IFREG else { return nil }
            let change = s.st_ctimespec
            if let started, Double(change.tv_sec) + Double(change.tv_nsec) / 1e9 >= started { return nil }
            hash.update(data: Data("\(file.path)\0\(s.st_dev):\(s.st_ino):\(s.st_size):\(change.tv_sec):\(change.tv_nsec)\n".utf8))
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Compare the same fixed probe, not unrelated user prompts or cached
    // generations. A speed increase must not lose any validated agent check.
    static func faster(_ trial: ModelBenchmarkResult, than baseline: ModelBenchmarkResult) -> Bool {
        guard trial.predictedTokens >= 32, baseline.predictedTokens >= 32,
              trial.decodeTokPerSec > baseline.decodeTokPerSec * 1.05,
              trial.prefillTokPerSec >= baseline.prefillTokPerSec * 0.90 else { return false }
        if let checks = baseline.agentReadiness {
            guard let other = trial.agentReadiness, !checks.toolCallValid || other.toolCallValid,
                  !checks.editAdherence || other.editAdherence,
                  checks.jsonAdherence != true || other.jsonAdherence == true else { return false }
        }
        if baseline.optimization?.toolCall == .native, trial.optimization?.toolCall != .native { return false }
        return true
    }

    static func winner(in records: [ModelBenchmarkResult], matching target: ModelBenchmarkResult.Config,
                       hasMTP: Bool) -> SpeculationStrategy? {
        guard target.backend == "metal", target.draftPath == nil, target.fingerprint == runtimeFingerprint else { return nil }
        let modes: [SpeculationStrategy] = hasMTP ? [.mtp2, .mtp1, .ngram, .off] : [.ngram, .off]
        var best: (mode: SpeculationStrategy, result: ModelBenchmarkResult)?
        var baseline: ModelBenchmarkResult?
        for mode in modes {
            var config = target
            config.speculation = mode.rawValue
            config.mtp = mode == .mtp2 || mode == .mtp1
            guard let measured = records.first(where: { $0.matches(config) }) else {
                if mode == modes.first { return nil }
                continue
            }
            if let baseline {
                guard faster(measured, than: baseline) else { continue }
                if let best, measured.decodeTokPerSec <= best.result.decodeTokPerSec { continue }
                best = (mode, measured)
            } else { baseline = measured }
        }
        return best?.mode
    }

    static func advice(for current: ModelBenchmarkResult, records: [ModelBenchmarkResult]) -> String? {
        guard let config = current.config, current.matches(config), config.fingerprint == runtimeFingerprint,
              let probe = current.optimization else { return nil }
        let alternatives = records.filter { candidate in
            guard let other = candidate.config, other.modelID == config.modelID, other.artifact == config.artifact,
                  other.fingerprint == config.fingerprint, other.sampling == config.sampling,
                  other.reasoningBudget == config.reasoningBudget, other.contextTokens >= config.contextTokens,
                  candidate.matches(other), !candidate.matches(config), other.backend != "mlx",
                  candidate.optimization != nil else { return false }
            return faster(candidate, than: current)
        }
        if let best = alternatives.max(by: { $0.decodeTokPerSec < $1.decodeTokPerSec }), let label = best.configSummary {
            return "Faster on this Mac: \(label) · \(best.compactDecode)."
        }
        if let speedup = probe.concurrencySpeedup, speedup > 1.05 {
            return "Use parallel requests for independent tasks (\(String(format: "%.2f", speedup))× measured throughput)."
        }
        if let speedup = probe.concurrencySpeedup, speedup < 0.95 {
            return "Serial requests were faster. Try a single slot to reduce memory use."
        }
        if config.backend == "metal", let acceptance = probe.speculativeAcceptance, acceptance < 0.2 {
            return "Few draft tokens were accepted. Compare with speculative decoding off."
        }
        if config.backend == "metal", config.parallelSlots == 1 {
            return "One slot measured. Try Auto slots for parallel workloads if the context fits."
        }
        return "Keep the current profile. No faster comparable configuration was measured."
    }
}
