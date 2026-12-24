import Foundation

struct ChatFailure: LocalizedError {
    private let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// Frozen at submission. A later opt-in never upgrades a live turn.
struct ChatTools: OptionSet {
    let rawValue: UInt8
    static let none: ChatTools = []
    static let fetch = ChatTools(rawValue: 1 << 0)
    static let read = ChatTools(rawValue: 1 << 1)
    static let create = ChatTools(rawValue: 1 << 2)
}

struct ChatToolCall {
    struct Function { fileprivate(set) var name = "", arguments = "" }
    fileprivate struct Fragment: Decodable {
        struct Function: Decodable { let name, arguments: String? }
        let index: Int
        let id, type: String?
        let function: Function?
    }
    private(set) var id = "", type = ""
    private(set) var function = Function()

    fileprivate init() {}

    fileprivate mutating func append(_ fragment: Fragment, argumentLimit: Int) throws {
        if let type = fragment.type {
            guard self.type.isEmpty || self.type == type else { throw ChatFailure("The model changed a streaming tool call’s type.") }
            self.type = type
        }
        if let id = fragment.id { self.id.append(id) }
        if let name = fragment.function?.name { function.name.append(name) }
        if let args = fragment.function?.arguments {
            guard function.arguments.utf8.count + args.utf8.count <= argumentLimit else { throw ChatFailure("The model returned oversized tool arguments.") }
            function.arguments.append(args)
        }
    }

    var payload: [String: Any] {
        ["id": id, "type": type, "function": ["name": function.name, "arguments": function.arguments]]
    }
}

// Parse framing at the byte level: UTF-8, line endings and event boundaries
// need not coincide with network reads. The caller bounds the entire stream.
private struct ChatEventReader {
    private static let dataField = Data("data:".utf8)
    private var line = Data(), event = Data()
    private var afterCR = false

    mutating func consume(_ byte: UInt8) -> Data? {
        if afterCR && byte == 10 { afterCR = false; return nil }
        afterCR = byte == 13
        guard afterCR || byte == 10 else { line.append(byte); return nil }
        if line.isEmpty {
            guard !event.isEmpty else { return nil }
            event.removeLast() // SSE joins consecutive data fields with a newline.
            let result = event
            event = Data()
            return result
        }
        defer { line.removeAll(keepingCapacity: true) }
        if line.starts(with: Self.dataField) || line.elementsEqual("data".utf8) {
            var value = line.dropFirst(Self.dataField.count)
            if value.first == 32 { value = value.dropFirst() }
            event.append(contentsOf: value)
            event.append(10)
        }
        return nil // Comments, id, event and retry are not completion payloads.
    }
}

// Most servers separate reasoning from content; some embed <think> blocks.
// Hold only a possible split delimiter, never the hidden reasoning itself.
private struct VisibleChatContent {
    private var hidden = false, carry = ""

    mutating func extract(_ fragment: String) -> String {
        if carry.isEmpty && !fragment.utf8.contains(60) { return hidden ? "" : fragment }
        let joined = carry + fragment
        carry = ""
        var rest = joined[...], visible = ""
        while !rest.isEmpty {
            let marker = hidden ? "</think>" : "<think>"
            if let match = rest.range(of: marker, options: .literal) {
                if !hidden { visible.append(contentsOf: rest[..<match.lowerBound]) }
                rest = rest[match.upperBound...]
                hidden.toggle()
            } else {
                var prefix = marker.dropLast()
                while !prefix.isEmpty && !rest.hasSuffix(prefix) { prefix = prefix.dropLast() }
                if !hidden { visible.append(contentsOf: rest.dropLast(prefix.count)) }
                carry = String(prefix)
                break
            }
        }
        return visible
    }

    var tail: String { hidden ? "" : carry }
}

struct ChatTiming: Decodable {
    fileprivate let predicted_n: Int
    private let predicted_per_second: Double?

    var label: String {
        let count = "\(predicted_n) \(predicted_n == 1 ? "token" : "tokens")"
        guard let rate = predicted_per_second, rate.isFinite, rate > 0 else { return count }
        return count + String(format: " · %.1f tok/s", rate)
    }
}

private struct ChatStreamReply {
    private struct Chunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable {
                // Do not decode reasoning or reasoning_content into the transcript.
                let content: String?
                let tool_calls: [ChatToolCall.Fragment]?
            }
            let index: Int?
            let delta: Delta?
            let finish_reason: String?
        }
        let choices: [Choice]
        let timings: ChatTiming?
    }
    let capabilities: ChatTools
    private let decoder = JSONDecoder()
    private var tools: [Int: ChatToolCall] = [:]
    private var finishReason: String?
    private var visible = VisibleChatContent()

    init(capabilities: ChatTools) { self.capabilities = capabilities }

    mutating func consume(_ event: Data, into output: ChatTextBuffer) throws {
        guard let chunk = try? decoder.decode(Chunk.self, from: event) else {
            throw ChatFailure("The local model returned an invalid streaming completion.")
        }
        if let timing = chunk.timings, timing.predicted_n > 0 { output.append("", timing: timing) }
        for choice in chunk.choices where choice.index == nil || choice.index == 0 {
            guard finishReason == nil else { throw ChatFailure("The model sent content after its completion finished.") }
            if capabilities == .none && (choice.delta?.tool_calls?.isEmpty == false || choice.finish_reason == "tool_calls") {
                throw ChatFailure("The model requested a tool. Tools are unavailable in this chat.")
            }
            if let text = choice.delta?.content { output.append(visible.extract(text)) }
            for part in choice.delta?.tool_calls ?? [] {
                guard (0..<8).contains(part.index) else { throw ChatFailure("The model exceeded the limit of 8 tool calls.") }
                // JSON escaping can take six bytes per byte of decoded text.
                try tools[part.index, default: ChatToolCall()].append(part, argumentLimit: capabilities.contains(.create) ? 64 * 1024 : 8192)
            }
            finishReason = choice.finish_reason
        }
    }

    func finish(into output: ChatTextBuffer) throws -> [ChatToolCall] {
        guard finishReason == (tools.isEmpty ? "stop" : "tool_calls") else {
            throw ChatFailure(capabilities == .none ? "The local model did not finish its answer." : "The local model did not finish its answer or tool calls.")
        }
        var calls: [ChatToolCall] = [], ids = Set<String>()
        for index in 0..<tools.count {
            guard let call = tools[index], !call.id.isEmpty, ids.insert(call.id).inserted,
                  !call.type.isEmpty, !call.function.name.isEmpty,
                  (try? JSONSerialization.jsonObject(with: Data(call.function.arguments.utf8))) is [String: Any] else {
                throw ChatFailure("The model returned incomplete or invalid tool calls.")
            }
            calls.append(call)
        }
        output.append(visible.tail)
        return calls
    }
}

// At most one main-queue delivery is pending. A timer (not just a timestamp
// checked on the next token) also delivers the tail if the server pauses.
final class ChatTextBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = "", scheduled = false
    private var pendingTiming: ChatTiming?
    private var nextDelivery = DispatchTime.now()
    private let receive: @MainActor (String, ChatTiming?) -> Void

    init(receive: @escaping @MainActor (String, ChatTiming?) -> Void) { self.receive = receive }

    fileprivate func append(_ delta: String, timing: ChatTiming? = nil) {
        guard !delta.isEmpty || timing != nil else { return }
        let deadline = lock.withLock { () -> DispatchTime? in
            pending.append(delta)
            if let timing { pendingTiming = timing }
            guard !scheduled else { return nil }
            scheduled = true
            return nextDelivery
        }
        if let deadline { DispatchQueue.main.asyncAfter(deadline: deadline) { self.flush() } }
    }

    @MainActor func flush() {
        let (text, timing) = lock.withLock {
            let update = (pending, pendingTiming)
            pendingTiming = nil
            pending = ""
            scheduled = false
            nextDelivery = .now() + .milliseconds(45)
            return update
        }
        if !text.isEmpty || timing != nil { receive(text, timing) }
    }
}

// Request limits, not token estimates. Only the worker can count a rendered
// prompt (including the template, tool schemas and any image embeddings).
struct ChatGeneration: Sendable {
    enum Workload {
        case quick, general, document, coding, reasoning, parallel, researchPlan, research, computer

        // Look only at the user's request, never untrusted files, tool results,
        // window labels, model names or previous turns.
        static func conversation(_ question: String, hasAttachments: Bool) -> Self {
            if question.range(of: #"```|\b(?:code|coding|debug|refactor|implement|unit tests?|stack trace)\b"#,
                              options: [.caseInsensitive, .regularExpression]) != nil { return .coding }
            if question.range(of: #"\b(?:prove|derive|step[ -]by[ -]step|reason through|think (?:carefully|through|deeply))\b"#,
                              options: [.caseInsensitive, .regularExpression]) != nil { return .reasoning }
            return hasAttachments ? .document : .general
        }

        fileprivate var limits: (output: Int, thinking: Int) {
            switch self {
            case .researchPlan: return (512, 0)
            case .quick, .computer: return (1024, 0)
            case .general: return (2048, 0)
            case .document: return (4096, 0)
            case .parallel, .research: return (4096, 1024)
            case .coding: return (8192, 2048)
            case .reasoning: return (8192, 4096)
            }
        }
    }

    let maxTokens: Int
    let thinking: Bool?
    let reasoningTokens: Int?

    init(_ workload: Workload, capabilities: ModelCapabilities) {
        let limits = workload.limits
        // Context is already per slot. Reserve at least half for input and
        // let the worker enforce exact fit. Stay conservative before discovery.
        let ceiling = capabilities.contextTokens.map { max(1, $0 / 2) } ?? 2048
        guard capabilities.thinking == true else {
            maxTokens = min(ceiling, limits.output)
            thinking = nil
            reasoningTokens = nil
            return
        }
        let budget: Int
        switch capabilities.reasoningBudget ?? .runtimeDefault {
        case .runtimeDefault:
            maxTokens = min(ceiling, limits.output)
            budget = min(limits.thinking, maxTokens / 2)
        case .off:
            maxTokens = min(ceiling, limits.output)
            budget = 0
        case .tokens(let configured):
            // Keep an explicit worker budget, adding room for the visible answer.
            maxTokens = min(ceiling, limits.output + configured)
            budget = configured
        case .unlimited:
            maxTokens = min(ceiling, max(8192, limits.output))
            budget = -1
        }
        thinking = budget != 0
        // A template switch alone doesn't imply a numeric budget contract.
        reasoningTokens = capabilities.reasoningBudget == nil ? nil : budget
    }
}

// Neither a model ID nor a tool argument ever participates in constructing a URL.
final class LocalChatAPI {
    private let port: Int
    private let session: URLSession
    private let fitToolResults: Bool
    private let worker: ModelCapabilities
    init(port: Int, fitToolResults: Bool = false, capabilities: ModelCapabilities = .init()) {
        self.worker = capabilities
        self.fitToolResults = fitToolResults
        self.port = port
        session = LoopbackHTTP.session(timeout: 180, resourceTimeout: 300)
    }
    deinit { session.invalidateAndCancel() }

    private static let responseLimit = 512 * 1024

    private func open(_ route: String, body: Data? = nil, responseLimit: Int = LocalChatAPI.responseLimit) async throws -> URLSession.AsyncBytes {
        try Task.checkCancellation()
        guard (1...65535).contains(port), let url = URL(string: "http://127.0.0.1:\(port)/\(route)") else {
            throw ChatFailure("Invalid local server port.")
        }
        var request = URLRequest(url: url)
        request.setValue(body == nil ? "application/json" : "text/event-stream", forHTTPHeaderField: "Accept")
        if let body {
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = body
        }
        let (bytes, response) = try await session.bytes(for: request)
        do {
            guard let http = response as? HTTPURLResponse else { throw ChatFailure("Invalid local server response.") }
            if (300..<400).contains(http.statusCode) { throw ChatFailure("The local server requested a redirect. No redirect was followed.") }
            let limit = (200..<300).contains(http.statusCode) ? responseLimit : Self.responseLimit
            guard response.expectedContentLength <= limit else { throw ChatFailure("The local server response was too large.") }
            guard (200..<300).contains(http.statusCode) else {
                struct APIError: Decodable { struct Detail: Decodable { let message: String }; let error: Detail }
                let data = try await collect(bytes)
                let detail = (try? JSONDecoder().decode(APIError.self, from: data))?.error.message
                throw ChatFailure("Local server error (HTTP \(http.statusCode))." + (detail.map { " " + $0.prefix(500) } ?? ""))
            }
            return bytes
        } catch { bytes.task.cancel(); throw error }
    }

    private func collect(_ bytes: URLSession.AsyncBytes) async throws -> Data {
        defer { bytes.task.cancel() }
        let data = try await withTaskCancellationHandler {
            var data = Data()
            for try await byte in bytes {
                guard data.count < Self.responseLimit else { throw ChatFailure("The local server response was too large.") }
                data.append(byte)
            }
            return data
        } onCancel: { bytes.task.cancel() }
        try Task.checkCancellation()
        return data
    }

    func capabilities() async throws -> [String] {
        struct Models: Decodable {
            struct Entry: Decodable { let capabilities: [String]? }
            let models, data: [Entry]?
        }
        let bytes = try await open("v1/models")
        let response = try JSONDecoder().decode(Models.self, from: await collect(bytes))
        return response.models?.first?.capabilities ?? response.data?.first?.capabilities ?? []
    }
    func supportsVision() async throws -> Bool {
        // /v1/models capabilities can be overridden by the user. /props describes
        // the actual modalities loaded by llama-server, not the advertised list.
        struct Props: Decodable { struct Modalities: Decodable { let vision: Bool }; let modalities: Modalities }
        let bytes = try await open("props")
        return try JSONDecoder().decode(Props.self, from: await collect(bytes)).modalities.vision
    }
    func servedModel() async throws -> String {
        struct Models: Decodable { struct Entry: Decodable { let id: String }; let data: [Entry] }
        let bytes = try await open("v1/models")
        let body = try await collect(bytes)
        guard let models = try? JSONDecoder().decode(Models.self, from: body),
              let id = models.data.first(where: { !$0.id.isEmpty })?.id else {
            throw ChatFailure("No served model was found at /v1/models. Check that the model is running.")
        }
        return id
    }

    private static func tool(_ name: String, _ description: String, properties: [String: [String: Any]], required: [String]) -> [String: Any] {
        let parameters: [String: Any] = ["type": "object", "properties": properties,
                                         "required": required, "additionalProperties": false]
        return ["type": "function", "function": ["name": name, "description": description, "parameters": parameters]]
    }
    private static func tool(_ name: String, _ description: String, _ path: String, content: [String: Any]? = nil) -> [String: Any] {
        var properties: [String: [String: Any]] = ["path": ["type": "string", "description": path]]
        properties["content"] = content
        return tool(name, description, properties: properties, required: content == nil ? ["path"] : ["path", "content"])
    }
    private static let fetchTool = tool("fetch_url", "Fetch the UTF-8 text of a public https URL. Private, local, and metadata addresses are denied and never fetched.",
                                        properties: ["url": ["type": "string", "description": "Public https:// URL"]], required: ["url"])
    private static let readTools = [
        tool("list_directory", "List entries in an approved workspace directory.", "Relative directory path; use . for the root."),
        tool("read_file", "Read UTF-8 text, including source code, inside the approved workspace (up to 32 KiB per file).", "Relative file path from the workspace root.")
    ]
    private static let proposalTool = tool("create_text_file", "Propose a new text file for the user's review. Never replaces a file. Only a separate user approval creates it.",
                                         "One visible, non-sensitive .txt or .md filename directly in the approved folder. No subdirectories.",
                                         content: ["type": "string", "maxLength": 8192, "description": "Exact UTF-8 text to create (up to 8192 UTF-8 bytes)."])

    func complete(model: String, messages: [[String: Any]], tools: ChatTools, generation: ChatGeneration? = nil,
                  responseSchema: [String: Any]? = nil, into output: ChatTextBuffer) async throws -> [ChatToolCall] {
        // Standalone Shortcuts use the verified worker snapshot; sessions pass
        // their live profile for each request. Sampling stays worker-owned.
        let profile = generation ?? ChatGeneration(.quick, capabilities: worker)
        var payload: [String: Any] = ["model": model, "messages": messages, "max_tokens": profile.maxTokens,
                                      "stream": true, "timings_per_token": true]
        if let responseSchema {
            payload["response_format"] = ["type": "json_schema", "json_schema": responseSchema] as [String: Any]
        }
        if let thinking = profile.thinking {
            payload["enable_thinking"] = thinking
            payload["chat_template_kwargs"] = ["enable_thinking": thinking]
            if let budget = profile.reasoningTokens { payload["reasoning_budget_tokens"] = budget }
        }
        // Native chat may shorten explicitly marked tool excerpts in the 4K
        // Splash profile. External API clients retain strict prompt-fit semantics.
        if fitToolResults && messages.contains(where: { $0["role"] as? String == "tool" }) {
            payload["roster_fit_tool_results"] = true
        }
        if !tools.isEmpty {
            var schemas = tools.contains(.read) ? Self.readTools : []
            if tools.contains(.fetch) { schemas.append(Self.fetchTool) }
            if tools.contains(.create) { schemas.append(Self.proposalTool) }
            payload["tools"] = schemas
        }
        // Each output token can carry its own JSON envelope and timings.
        let streamLimit = min(65_536, max(2048, profile.maxTokens)) * 1024
        let bytes = try await open("v1/chat/completions", body: JSONSerialization.data(withJSONObject: payload), responseLimit: streamLimit)
        defer { bytes.task.cancel() }
        return try await withTaskCancellationHandler {
            var reader = ChatEventReader(), reply = ChatStreamReply(capabilities: tools), count = 0
            for try await byte in bytes {
                count += 1
                guard count <= streamLimit else { throw ChatFailure("The local model response was too large.") }
                guard let event = reader.consume(byte) else { continue }
                try Task.checkCancellation()
                if event.elementsEqual("[DONE]".utf8) { return try reply.finish(into: output) }
                try reply.consume(event, into: output)
            }
            throw ChatFailure("The local model’s response stream ended unexpectedly.")
        } onCancel: { bytes.task.cancel() }
    }
}
