import Darwin
import Foundation

enum AutopilotMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case localOnly = "local-only"
    case localFirst = "local-first"
    case shield = "shield"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .localOnly: return "Local Only"
        case .localFirst: return "Local-First"
        case .shield: return "Shield"
        }
    }

    var shortLabel: String { title }

    var subtitle: String {
        switch self {
        case .localOnly:
            return "100% offline air-gap. Zero bytes leave this Mac; agent tiers map to local roles."
        case .localFirst:
            return "Runs locally by default. Escalates to Deep or cloud only on tool loops, context limits, or @frontier."
        case .shield:
            return "Keeps primary turns on cloud while offloading fast subagents, search, and compaction locally."
        }
    }

    var symbol: String {
        switch self {
        case .localOnly: return "lock.shield"
        case .localFirst: return "bolt.shield"
        case .shield: return "shield.lefthalf.filled"
        }
    }

    var usesCloud: Bool { self != .localOnly }
}

enum ClientTier: String, Equatable, Sendable {
    case fast
    case code
    case deep

    var role: ModelRole {
        switch self {
        case .fast: return .fast
        case .code: return .code
        case .deep: return .deep
        }
    }
}

enum CloudUpstream: String, Equatable, Hashable, Sendable {
    case anthropic
    case openai

    var baseURL: URL {
        switch self {
        case .anthropic: return URL(string: "https://api.anthropic.com")!
        case .openai: return URL(string: "https://api.openai.com")!
        }
    }

    var defaultModel: String {
        switch self {
        case .anthropic: return "claude-sonnet-4-6"
        case .openai: return "gpt-5"
        }
    }

    var displayName: String {
        switch self {
        case .anthropic: return "Anthropic"
        case .openai: return "OpenAI"
        }
    }
}

enum TierClassifier {
    private static let anthropicFast = [
        "claude-haiku-", "claude-3-haiku", "claude-3-5-haiku", "claude-4-haiku", "claude-4-5-haiku"
    ]
    private static let anthropicCode = [
        "claude-sonnet-", "claude-3-5-sonnet", "claude-3-7-sonnet", "claude-4-sonnet", "claude-4-5-sonnet", "claude-4-6-sonnet"
    ]
    private static let anthropicDeep = [
        "claude-opus-", "claude-3-opus", "claude-4-opus", "claude-4-5-opus", "claude-4-6-opus"
    ]

    private static let openaiFast = [
        "gpt-4o-mini", "gpt-4.1-mini", "gpt-4.1-nano", "gpt-5-mini", "gpt-5-nano", "o3-mini", "o4-mini", "codex-mini"
    ]
    private static let openaiDeep = [
        "o1-pro", "o3-pro", "gpt-5-pro", "gpt-5.2-pro", "gpt-5.3-pro"
    ]
    private static let openaiDeepExact: Set<String> = ["o1", "o3"]
    private static let openaiCodePrefixes = [
        "gpt-5-codex", "gpt-5.1-codex", "gpt-5.2-codex", "gpt-5.3-codex", "codex-1",
        "gpt-4o-", "gpt-4.1-", "gpt-5-"
    ]
    private static let openaiCodeExact: Set<String> = ["gpt-4o", "gpt-4.1", "gpt-5"]

    static func classify(model: String, path: String) -> (tier: ClientTier, upstream: CloudUpstream)? {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if anthropicFast.contains(where: { lower.hasPrefix($0) }) { return (.fast, .anthropic) }
        if anthropicCode.contains(where: { lower.hasPrefix($0) }) { return (.code, .anthropic) }
        if anthropicDeep.contains(where: { lower.hasPrefix($0) }) { return (.deep, .anthropic) }
        if openaiFast.contains(where: { lower.hasPrefix($0) }) { return (.fast, .openai) }
        if openaiDeepExact.contains(lower) || openaiDeep.contains(where: { lower.hasPrefix($0) }) { return (.deep, .openai) }
        if openaiCodeExact.contains(lower) || openaiCodePrefixes.contains(where: { lower.hasPrefix($0) }) { return (.code, .openai) }
        _ = path
        return nil
    }

    static func inferClientName(path: String, extraHeaders: [(String, String)]) -> String {
        if path.hasPrefix("/v1/messages") || extraHeaders.contains(where: { $0.0.lowercased() == "anthropic-version" }) {
            return "Claude Code"
        }
        if path.hasPrefix("/v1/responses") {
            return "Codex"
        }
        return "OpenCode / API"
    }

    static func upstream(for path: String) -> CloudUpstream {
        path.hasPrefix("/v1/messages") ? .anthropic : .openai
    }

    private static func stripFrontierPrefix(_ text: String) -> (matched: Bool, stripped: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("@frontier") else { return (false, text) }
        let after = trimmed.dropFirst("@frontier".count)
        guard after.isEmpty || after.first?.isWhitespace == true else { return (false, text) }
        let remainder = after.trimmingCharacters(in: .whitespacesAndNewlines)
        return (true, remainder.isEmpty ? "Continue." : remainder)
    }

    static func extractFrontierEscalation(path: String, payload: [String: Any]) -> (triggered: Bool, strippedPayload: [String: Any]) {
        var copy = payload
        if path.hasPrefix("/v1/responses") {
            if let text = copy["input"] as? String {
                let res = stripFrontierPrefix(text)
                if res.matched {
                    copy["input"] = res.stripped
                    return (true, copy)
                }
                return (false, payload)
            }
            if var items = copy["input"] as? [[String: Any]] {
                for index in items.indices.reversed() {
                    guard (items[index]["role"] as? String) == "user" else { continue }
                    if let content = items[index]["content"] as? String {
                        let res = stripFrontierPrefix(content)
                        if res.matched {
                            items[index]["content"] = res.stripped
                            copy["input"] = items
                            return (true, copy)
                        }
                    } else if var parts = items[index]["content"] as? [[String: Any]] {
                        for pIdx in parts.indices {
                            if let text = parts[pIdx]["text"] as? String {
                                let res = stripFrontierPrefix(text)
                                if res.matched {
                                    parts[pIdx]["text"] = res.stripped
                                    items[index]["content"] = parts
                                    copy["input"] = items
                                    return (true, copy)
                                }
                                break
                            }
                        }
                    }
                    break
                }
            }
            return (false, payload)
        }
        guard var messages = copy["messages"] as? [[String: Any]] else { return (false, payload) }
        for index in messages.indices.reversed() {
            guard (messages[index]["role"] as? String) == "user" else { continue }
            if let text = messages[index]["content"] as? String {
                let res = stripFrontierPrefix(text)
                if res.matched {
                    messages[index]["content"] = res.stripped
                    copy["messages"] = messages
                    return (true, copy)
                }
            } else if var blocks = messages[index]["content"] as? [[String: Any]] {
                for bIdx in blocks.indices {
                    guard (blocks[bIdx]["type"] as? String) == "text",
                          let text = blocks[bIdx]["text"] as? String else { continue }
                    let res = stripFrontierPrefix(text)
                    if res.matched {
                        blocks[bIdx]["text"] = res.stripped
                        messages[index]["content"] = blocks
                        copy["messages"] = messages
                        return (true, copy)
                    }
                    break
                }
            }
            break
        }
        return (false, payload)
    }
}

/// Request evidence for automatic local selection, not reported usage or a tokenizer.
/// Inspect message/content blocks only: a tool schema or argument named "image" is not media.
struct LocalWorkload: Sendable {
    private(set) var needsVision = false
    private(set) var needsTools = false
    private(set) var unsupportedMedia = false
    private(set) var inputTokens = 0
    let outputLimit: Int
    let thinkingEnabled: Bool?

    func nearContextLimit(_ context: Int) -> Bool {
        context > 0 && inputTokens > context * 92 / 100
    }

    init(_ payload: [String: Any]) {
        let limit = (payload["n_predict"] as? Int) ?? (payload["max_completion_tokens"] as? Int)
            ?? (payload["max_output_tokens"] as? Int) ?? (payload["max_tokens"] as? Int)
        outputLimit = max(0, limit ?? 0)
        thinkingEnabled = (payload["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool
            ?? payload["enable_thinking"] as? Bool
        let choice = (payload["tool_choice"] as? String) ?? (payload["tool_choice"] as? [String: Any])?["type"] as? String
        needsTools = choice == "required" || choice == "any" || choice == "function" || choice == "tool" ||
            (choice != "none" && (payload["tools"] as? [Any])?.isEmpty == false) ||
            payload["function_call"] is [String: Any] ||
            ((payload["function_call"] as? String) != "none" && (payload["functions"] as? [Any])?.isEmpty == false)
        unsupportedMedia = (payload["modalities"] as? [String])?.contains(where: { $0 != "text" }) == true

        var bytes = 0
        for key in ["messages", "input", "system", "instructions", "prompt", "tools", "functions"] {
            if let value = payload[key] {
                bytes += measure(value, inspectBlocks: key == "messages" || key == "input")
            }
        }
        inputTokens = bytes / 4
    }

    // Coarse text-size heuristic. Never charge an image's base64 transport bytes as prompt
    // text: doing so would turn ordinary screenshots into Local-First context escalations.
    private mutating func measure(_ value: Any, inspectBlocks: Bool) -> Int {
        if let text = value as? String { return text.utf8.count }
        if let list = value as? [Any] {
            var bytes = 2
            for item in list { bytes += measure(item, inspectBlocks: inspectBlocks) + 1 }
            return bytes
        }
        guard let object = value as? [String: Any] else { return 1 }
        if inspectBlocks {
            switch object["type"] as? String {
            case "image", "image_url", "input_image":
                needsVision = true
                return 0
            case "audio", "input_audio", "video", "video_url", "input_video", "document", "file", "input_file":
                unsupportedMedia = true
                return 0
            case "tool_use", "tool_result", "function_call", "function_call_output", "custom_tool_call", "custom_tool_call_output":
                needsTools = true
            default: break
            }
            let role = object["role"] as? String
            if role == "tool" || role == "function" || (object["tool_calls"] as? [Any])?.isEmpty == false ||
                object["function_call"] is [String: Any] {
                needsTools = true
            }
        }
        var bytes = 2
        for (key, item) in object {
            bytes += key.utf8.count + 4 + measure(item, inspectBlocks: inspectBlocks && (key == "content" || key == "output"))
        }
        return bytes
    }
}

enum PayloadNormalizer {
    private static let localOnlyKeys = [
        "enable_thinking", "chat_template_kwargs", "reasoning_budget_tokens",
        "thinking_budget_tokens", "cache_prompt", "n_predict"
    ]

    private static func stripCacheControl(_ value: Any) -> Any {
        if var dict = value as? [String: Any] {
            dict.removeValue(forKey: "cache_control")
            for (k, v) in dict {
                dict[k] = stripCacheControl(v)
            }
            return dict
        }
        if let list = value as? [Any] {
            return list.map(stripCacheControl)
        }
        return value
    }

    static func forLocal(_ payload: [String: Any], path: String) -> [String: Any] {
        var body = payload
        for key in ["system", "tools", "messages", "input"] {
            if let value = body[key] {
                body[key] = stripCacheControl(value)
            }
        }
        if path.hasPrefix("/v1/messages"), var messages = body["messages"] as? [[String: Any]] {
            for i in messages.indices {
                guard (messages[i]["role"] as? String) == "assistant",
                      let blocks = messages[i]["content"] as? [[String: Any]] else { continue }
                let filtered = blocks.filter { block in
                    let type = block["type"] as? String
                    if type == "thinking" || type == "redacted_thinking" {
                        return block["signature"] == nil
                    }
                    return true
                }
                if filtered.count != blocks.count {
                    messages[i]["content"] = filtered.isEmpty ? [["type": "text", "text": " "]] : filtered
                }
            }
            body["messages"] = messages
        }
        return body
    }

    static func forCloud(_ payload: [String: Any], path: String, upstream: CloudUpstream, targetModel: String) -> [String: Any] {
        var body = payload
        body["model"] = targetModel
        for key in localOnlyKeys {
            body.removeValue(forKey: key)
        }
        if upstream == .anthropic || path.hasPrefix("/v1/messages") {
            if var messages = body["messages"] as? [[String: Any]] {
                for i in messages.indices {
                    guard (messages[i]["role"] as? String) == "assistant",
                          let blocks = messages[i]["content"] as? [[String: Any]] else { continue }
                    let filtered = blocks.filter { block in
                        guard (block["type"] as? String) == "thinking" else { return true }
                        let sig = block["signature"] as? String
                        return sig?.isEmpty == false
                    }
                    if filtered.count != blocks.count {
                        messages[i]["content"] = filtered.isEmpty ? [["type": "text", "text": " "]] : filtered
                    }
                }
                body["messages"] = messages
            }
        }
        return body
    }
}

struct AutopilotLedger: Codable, Equatable, Sendable {
    var periodStart: Date = Date()
    var localRequests: Int = 0
    var cloudRequests: Int = 0
    var localPromptTokens: Int = 0
    var localCachedTokens: Int = 0
    var localOutputTokens: Int = 0
    var cloudPromptTokens: Int = 0
    var cloudOutputTokens: Int = 0
    var subagentsOffloaded: Int = 0
    var loopsRescued: Int = 0
    var toolRepairs: Int = 0
    var cacheBustAlerts: Int = 0

    var totalRequests: Int { localRequests + cloudRequests }
    var localTokens: Int { localPromptTokens + localOutputTokens }
    var cloudTokens: Int { cloudPromptTokens + cloudOutputTokens }
    var totalTokens: Int { localTokens + cloudTokens }

    var localSharePercent: Int? {
        if totalTokens > 0 {
            return min(100, Int((Double(localTokens) / Double(totalTokens) * 100.0).rounded()))
        }
        guard totalRequests > 0 else { return nil }
        return min(100, Int((Double(localRequests) / Double(totalRequests) * 100.0).rounded()))
    }

    var localCacheHitPercent: Int? {
        guard localPromptTokens > 0 else { return nil }
        return min(100, Int((Double(localCachedTokens) / Double(localPromptTokens) * 100.0).rounded()))
    }

    /// Conservative estimated cloud spend avoided (blended $3/M input, $15/M output).
    var estimatedSavedUSD: Double {
        let raw = (Double(localPromptTokens) * 3.0 + Double(localOutputTokens) * 15.0) / 1_000_000.0
        return (raw * 100.0).rounded() / 100.0
    }

    mutating func rollWeekIfNeeded(now: Date = Date()) {
        if now.timeIntervalSince(periodStart) >= 7 * 86_400 {
            self = AutopilotLedger(periodStart: now)
        }
    }

    static func formatTokenCount(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000.0) }
        if count >= 1_000 { return String(format: "%.1fK", Double(count) / 1_000.0) }
        return "\(count)"
    }

    static func defaultURL() -> URL {
        #if PANEL_TEST
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("LocalModelsPanel-autopilot-\(ProcessInfo.processInfo.processIdentifier).json")
        #else
        let env = ProcessInfo.processInfo.environment
        let home = (env["CFFIXED_USER_HOME"] ?? env["HOME"]).map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? FileManager.default.homeDirectoryForCurrentUser
        return home.appendingPathComponent("Library/Application Support/Local Models/Activity/autopilot-ledger.json")
        #endif
    }

    static func load(from url: URL = defaultURL()) -> AutopilotLedger {
        let openPath: String
        if let canonical = realpath(url.path, nil) {
            openPath = String(cString: canonical)
            free(canonical)
        } else {
            openPath = url.path
        }
        let fd = Darwin.open(openPath, O_RDONLY | O_NOFOLLOW_ANY | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { return AutopilotLedger() }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_size > 0, info.st_size <= 65_536,
              let data = try? handle.read(upToCount: 65_536),
              var decoded = try? JSONDecoder().decode(AutopilotLedger.self, from: data) else {
            return AutopilotLedger()
        }
        decoded.rollWeekIfNeeded()
        return decoded
    }

    func save(to url: URL = Self.defaultURL()) throws {
        let data = try JSONEncoder().encode(self)
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dirPath: String
        if let canonical = realpath(directory.path, nil) {
            dirPath = String(cString: canonical)
            free(canonical)
        } else {
            dirPath = directory.path
        }
        let dir = Darwin.open(dirPath, O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard dir >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { Darwin.close(dir) }
        let temporary = ".autopilot-\(UUID().uuidString)"
        let fd = openat(dir, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { unlinkat(dir, temporary, 0) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.close()
        guard renameat(dir, temporary, dir, url.lastPathComponent) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

struct ActiveAgentEvent: Identifiable, Equatable, Sendable {
    let id: UUID
    let timestamp: Date
    let client: String
    let tier: String
    let destination: String
    let modelName: String
    let decodeTPS: Double?
    let cacheHitPercent: Int?
    let note: String?

    init(id: UUID = UUID(), timestamp: Date = Date(), client: String, tier: String, destination: String,
         modelName: String, decodeTPS: Double? = nil, cacheHitPercent: Int? = nil, note: String? = nil) {
        self.id = id
        self.timestamp = timestamp
        self.client = client
        self.tier = tier
        self.destination = destination
        self.modelName = modelName
        self.decodeTPS = decodeTPS
        self.cacheHitPercent = cacheHitPercent
        self.note = note
    }
}

struct CacheBustTracker: Sendable {
    private var previous: [String: (promptTokens: Int, cacheHitPercent: Int)] = [:]

    mutating func observe(modelID: String, promptTokens: Int, cachedTokens: Int) -> String? {
        guard promptTokens >= 2048 else { return nil }
        let hit = min(100, Int((Double(max(0, cachedTokens)) / Double(promptTokens) * 100.0).rounded()))
        defer { previous[modelID] = (promptTokens, hit) }
        guard let prior = previous[modelID], prior.promptTokens >= 2048, prior.cacheHitPercent >= 60, hit < 15 else {
            return nil
        }
        return "KV prefix dropped to \(hit)% — prompt prefix changed"
    }
}
