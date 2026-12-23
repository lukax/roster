import Foundation

struct SplashHTTPError: LocalizedError {
    let status: Int
    let detail: String
    init(_ status: Int = 400, _ detail: String) { self.status = status; self.detail = detail }
    var errorDescription: String? { detail }
}

/// The engine's own end of one request, by its error code, as a client can act on it.
struct SplashRefusal: Error {
    let code: String, retryable: Bool, promptTokens: Int
    /// The prompt tokens memory holds now, for a request that does not fit even alone; 0 otherwise.
    let fitsTokens: Int

    var response: SplashHTTPError {
        switch code {
        // A prompt over what memory holds is a prompt over the context: an agent compacts its
        // history on a 400, where a 503 makes it send the same prompt again.
        case "capacity_exhausted":
            let counts = (1..<promptTokens).contains(fitsTokens) ? ": \(promptTokens) tokens, \(fitsTokens) fit now" : ""
            return SplashHTTPError(400, "Prompt does not fit the memory available to this model" + counts)
        case "deadline_exceeded": return SplashHTTPError(504, "Splash request timed out")
        default: return retryable ? SplashHTTPError(503, "Splash is short of memory for this request; retry it") : SplashHTTPError(500, "Splash inference failed")
        }
    }
}

typealias SplashObject = [String: Any]

struct SplashImage {
    var offset: Int
    let tokens: Int, gridHeight: Int, gridWidth: Int, pixels: Data
}

struct SplashPrompt {
    private(set) var tokens: [Int32]
    private(set) var images: [SplashImage] = []
    let startsThinking: Bool
    // What the engine may cache apart from the conversation, as token counts: `head`, the system
    // prompt and tools before the first other message, which other conversations share, and
    // `opening`, the template's reply opening at the end, which the next turn may render otherwise.
    let head: Int, opening: Int

    /// Raw text: no template, so nothing but the whole prompt to cache.
    init(tokens: [Int32], startsThinking: Bool) {
        self.tokens = tokens; self.startsThinking = startsThinking; head = 0; opening = 0
    }
    /// A rendered chat prompt. The template opens every message with the `turn` token and its role,
    /// and request text never tokenizes to `turn`: the last one opens the reply, and the first not
    /// followed by the system role ends the head. Either id is -1 where the vocabulary has none.
    init(chat tokens: [Int32], startsThinking: Bool, turn: Int32, systemRole: Int32) {
        self.tokens = tokens; self.startsThinking = startsThinking
        guard turn >= 0, let last = tokens.lastIndex(of: turn), last > 0, last < tokens.count - 1 else { head = 0; opening = 0; return }
        opening = tokens.count - last
        head = systemRole < 0 ? 0 : (0...last).first { tokens[$0] == turn && tokens[$0 + 1] != systemRole } ?? 0
    }

    // EngineBridge enables special tokens only for template literals. Widen those IDs,
    // not substrings of the rendered text. Neither the system head nor the reply opening
    // may contain an image, so their lengths survive expansion.
    func expanding(_ prepared: [SplashImage], pad: Int32) throws -> SplashPrompt {
        guard !prepared.isEmpty else { return self }
        let mismatch = SplashHTTPError(400, "Image input does not match the model template")
        var result = self, cursor = 0
        result.tokens = []
        result.tokens.reserveCapacity(tokens.count + prepared.reduce(0) { $0 + $1.tokens - 1 })
        result.images = prepared
        for i in prepared.indices {
            guard let index = tokens[cursor...].firstIndex(of: pad),
                  index >= head, index < tokens.count - opening else { throw mismatch }
            result.tokens.append(contentsOf: tokens[cursor..<index])
            result.images[i].offset = result.tokens.count
            result.tokens.append(contentsOf: repeatElement(pad, count: prepared[i].tokens))
            cursor = index + 1
        }
        guard !tokens[cursor...].contains(pad) else { throw mismatch }
        result.tokens.append(contentsOf: tokens[cursor...])
        return result
    }
}

struct SplashChat {
    let messages: [SplashObject]
    let tools: [SplashObject]
    let schemas: [String: SplashObject]
    let imageURLs: [String]

    init(_ body: SplashObject, hasVision: Bool = false) throws {
        guard let raw = body["messages"] as? [SplashObject], !raw.isEmpty else {
            throw SplashHTTPError(400, "Expected a nonempty messages array")
        }
        var normalized = [SplashObject](), urls = [String]()
        for message in raw {
            guard let role = message["role"] as? String, ["system", "developer", "user", "assistant", "tool"].contains(role) else {
                throw SplashHTTPError(400, "Unsupported message role")
            }
            var m: SplashObject = ["role": role == "developer" ? "system" : role]
            if let text = message["content"] as? String { m["content"] = text }
            else if let parts = message["content"] as? [SplashObject] {
                var text = "", content = [SplashObject]()
                for part in parts {
                    switch part["type"] as? String {
                    case "text":
                        guard let value = part["text"] as? String else { throw SplashHTTPError(400, "Expected a text part") }
                        text += value
                    case "image_url", "input_image":
                        guard hasVision else { throw SplashHTTPError(400, "This Splash package does not support image input") }
                        guard role == "user" || role == "tool" else { throw SplashHTTPError(400, "Expected images in user or tool messages") }
                        let image = part["image_url"]
                        guard let url = (image as? SplashObject)?["url"] as? String ?? image as? String,
                              url.hasPrefix("data:image/") else { throw SplashHTTPError(400, "Only base64 image data URLs are supported") }
                        guard urls.count < 32 else { throw SplashHTTPError(400, "At most 32 images are supported per request") }
                        if !text.isEmpty { content.append(["type": "text", "text": text]); text = "" }
                        // Keep only the part's position in the template. Neither the base64 nor
                        // extra client keys that could trigger template branches belong there.
                        content.append(["type": "image_url", "image_url": ["index": urls.count]])
                        urls.append(url)
                    default: throw SplashHTTPError(400, "Unsupported message content part")
                    }
                }
                if content.isEmpty { m["content"] = text }
                else {
                    if !text.isEmpty { content.append(["type": "text", "text": text]) }
                    m["content"] = content
                }
            } else if role == "assistant", message["tool_calls"] != nil, message["content"] == nil || message["content"] is NSNull {
                m["content"] = ""
            } else { throw SplashHTTPError(400, "Expected text message content") }

            if let rawCalls = message["tool_calls"] {
                guard role == "assistant", let calls = rawCalls as? [SplashObject], !calls.isEmpty else {
                    throw SplashHTTPError(400, "Invalid assistant tool calls")
                }
                m["tool_calls"] = try calls.map { call -> SplashObject in
                    guard call["type"] as? String == "function", let id = call["id"] as? String, !id.isEmpty,
                          let fn = call["function"] as? SplashObject, let name = fn["name"] as? String, Self.validName(name) else {
                        throw SplashHTTPError(400, "Invalid tool call history")
                    }
                    let args: SplashObject
                    if let a = fn["arguments"] as? String, let a = try? JSONSerialization.jsonObject(with: Data(a.utf8)) as? SplashObject { args = a }
                    else if let a = fn["arguments"] as? SplashObject { args = a }
                    else { throw SplashHTTPError(400, "Expected JSON object tool arguments") }
                    guard args.keys.allSatisfy(Self.validName) else { throw SplashHTTPError(400, "Invalid tool parameter name") }
                    return ["id": id, "type": "function", "function": ["name": name, "arguments": args]]
                }
            }
            if role == "tool" {
                guard let id = message["tool_call_id"] as? String, !id.isEmpty else { throw SplashHTTPError(400, "Missing tool_call_id") }
                m["tool_call_id"] = id
            }
            // The template renders an earlier turn's reasoning back to the model. As request text it
            // is tokenized without control tokens, so a spelled delimiter stays literal.
            if role == "assistant", let reasoning = (message["reasoning_content"] ?? message["reasoning"]) as? String, !reasoning.isEmpty {
                m["reasoning_content"] = reasoning
            }
            normalized.append(m)
        }
        let available = try Self.functionTools(body["tools"])
        let choice = body["tool_choice"] ?? "auto"
        guard let choice = choice as? String, ["auto", "none"].contains(choice) else {
            throw SplashHTTPError(400, "Only auto and none tool choices are supported")
        }
        tools = choice == "none" ? [] : available.tools
        schemas = choice == "none" ? [:] : available.schemas
        messages = normalized
        imageURLs = urls
    }

    static func validName(_ name: String) -> Bool {
        (1...64).contains(name.utf8.count) && name.utf8.allSatisfy { b in
            (65...90).contains(b) || (97...122).contains(b) || (48...57).contains(b) || b == 95 || b == 45 || b == 46
        }
    }

    private static func functionTools(_ value: Any?) throws -> (tools: [SplashObject], schemas: [String: SplashObject]) {
        guard let value else { return ([], [:]) }
        guard let tools = value as? [SplashObject] else { throw SplashHTTPError(400, "Invalid tools array") }
        var schemas = [String: SplashObject]()
        for tool in tools {
            guard tool["type"] as? String == "function", let fn = tool["function"] as? SplashObject,
                  let name = fn["name"] as? String, validName(name), schemas[name] == nil else {
                throw SplashHTTPError(400, "Expected uniquely named function tools")
            }
            if let params = fn["parameters"] {
                guard let schema = params as? SplashObject else { throw SplashHTTPError(400, "Invalid function parameters") }
                schemas[name] = schema
            } else { schemas[name] = [:] }
            if fn["strict"] as? Bool == true { throw SplashHTTPError(400, "Strict tool grammars are not supported") }
        }
        return (tools, schemas)
    }
}

// A shared ceiling leaves short results whole and gives long results equal room.
// The marker is included in the byte ceiling, so truncation never expands a result.
struct SplashToolResults {
    static let marker = "\n[Tool output truncated for context]"
    private let results: [(index: Int, bytes: Int, content: Any)]
    let maxBytes: Int
    var isEmpty: Bool { results.isEmpty }
    private(set) var messages: [SplashObject]

    init(_ messages: [SplashObject]) {
        self.messages = messages
        var results: [(Int, Int, Any)] = [], maxBytes = 0
        for (index, message) in messages.enumerated() where message["role"] as? String == "tool" {
            guard let content = message["content"] else { continue }
            let bytes: Int
            if let text = content as? String { bytes = text.utf8.count }
            else if let parts = content as? [SplashObject] {
                bytes = parts.reduce(0) { $0 + (($1["text"] as? String)?.utf8.count ?? 0) }
            } else { continue }
            results.append((index, bytes, content)); maxBytes = max(maxBytes, bytes)
        }
        self.results = results; self.maxBytes = maxBytes
    }

    mutating func apply(byteCap: Int) {
        for (index, count, content) in results {
            if count <= byteCap { messages[index]["content"] = content; continue }
            var remaining = byteCap - Self.marker.utf8.count
            func clipped(_ text: String) -> String {
                let bytes = text.utf8
                if bytes.count <= remaining { remaining -= bytes.count; return text }
                var end = bytes.index(bytes.startIndex, offsetBy: remaining)
                while bytes[end] & 0xc0 == 0x80 { bytes.formIndex(before: &end) }
                remaining = -1
                return String(decoding: bytes[..<end], as: UTF8.self) + Self.marker
            }
            if let text = content as? String { messages[index]["content"] = clipped(text) }
            else if let parts = content as? [SplashObject] {
                // One text budget and one marker per result; never trim away an image.
                messages[index]["content"] = parts.compactMap { part -> SplashObject? in
                    guard let text = part["text"] as? String else { return part }
                    return remaining < 0 ? nil : ["type": "text", "text": clipped(text)]
                }
            }
        }
    }
}

// Only fixed descriptions cross the log, HTTP and retry-prompt boundaries. Never interpolate
// generated names, arguments or reasoning, even when the call cannot be parsed.
enum SplashToolFailure: String, Error {
    case disabled = "tools disabled"
    case tooMany = "too many calls"
    case tooLarge = "call too large"
    case delimiter = "unexpected call delimiter"
    case reasoning = "reasoning inside call"
    case incomplete = "unclosed call"
    case syntax = "invalid function or parameter tags"
    case name = "invalid function or parameter name"
    case duplicate = "duplicate parameter"
    case json = "invalid JSON parameter"
    case type = "wrong parameter type"
    case extra = "unexpected parameter"
    case missing = "missing required parameter"
    case trailing = "trailing data after function"
    case noReplacement = "no complete replacement call"
    case unknown = "replacement tool not offered"

    var response: SplashHTTPError {
        SplashHTTPError(502, "The model returned an invalid tool call: \(rawValue)")
    }
}

// Incremental channel projection for the package's Qwen4 template. Reasoning is a channel of its
// own, never content; delay a call until its closing tag and the entire argument object have been validated.
struct SplashProjection {
    private var hidden: Int, literalHidden = 0, pending = "", callBody: String?
    // Text after a <tool_call> token inside reasoning, until it reads as a call's opening or not.
    private var opening: String?
    private static let callStart = "\n<function="
    private let schemas: [String: SplashObject]?
    private let requireOffered: Bool
    private(set) var calls = [SplashObject]()
    // An agent batches independent reads in one reply. The bound only stops a runaway reply; it is
    // the index range the Messages and Responses adapters accept.
    private static let maxCalls = 128

    init(thinking: Bool, schemas: [String: SplashObject]?, requireOffered: Bool = false) {
        hidden = thinking ? 1 : 0; self.schemas = schemas; self.requireOffered = requireOffered
    }

    // A spelled delimiter in ordinary BPE text can NEVER end native private reasoning
    // or create a tool action (e.g. the model is writing code about the chat format).
    mutating func push(_ piece: String) throws -> (content: String, reasoning: String) {
        if hidden > 0 {
            guard let held = opening.map({ $0 + piece }) else { return ("", piece) }
            if Self.callStart.hasPrefix(held) { opening = held; return ("", "") }
            opening = nil
            guard held.hasPrefix(Self.callStart) else { return ("", "<tool_call>" + held) }
            // The model called a tool without closing its reasoning: the call's opening ends it.
            guard calls.count < Self.maxCalls else { throw SplashToolFailure.tooMany }
            hidden = 0; callBody = ""; try appendCall(held[...]); return ("", "")
        }
        if callBody != nil { try appendCall(piece[...]); return ("", "") }
        if pending.isEmpty && !piece.utf8.contains(60) { return (literalHidden == 0 ? piece : "", "") }
        var rest = (pending + piece)[...], visible = ""
        pending = ""
        while !rest.isEmpty {
            let tags = ["<think>", "</think>"]
            let found = tags.compactMap { tag in rest.range(of: tag, options: .literal).map { (tag, $0) } }.min { $0.1.lowerBound < $1.1.lowerBound }
            let end: String.Index
            if let found { end = found.1.lowerBound }
            else {
                let held = tags.map { tag -> Int in
                    var p = tag.dropLast(); while !p.isEmpty && !rest.hasSuffix(p) { p = p.dropLast() }; return p.count
                }.max() ?? 0
                end = rest.index(rest.endIndex, offsetBy: -held); pending = String(rest[end...])
            }
            if literalHidden == 0 { visible += rest[..<end] }
            guard let (tag, range) = found else { break }
            rest = rest[range.upperBound...]
            literalHidden = tag == "<think>" ? literalHidden + 1 : max(0, literalHidden - 1)
        }
        return (visible, "")
    }

    // Only called for an actual delimiter ID in the loaded GGUF vocabulary.
    mutating func control(_ tag: String) throws -> (content: String, reasoning: String) {
        // A held opening that another token interrupts was never a call: it stays reasoning.
        let stray = opening.map { "<tool_call>" + $0 } ?? ""
        opening = nil
        let carry = hidden == 0 && literalHidden == 0 ? pending : ""
        pending = ""
        switch tag {
        case "<think>":
            guard callBody == nil else { throw SplashToolFailure.reasoning }
            hidden += 1
        case "</think>":
            if hidden > 0 { hidden -= 1 } else { literalHidden = max(0, literalHidden - 1) }
        default:
            if tag == "<tool_call>", hidden > 0, schemas?.isEmpty == false { opening = ""; break }
            guard hidden == 0 && literalHidden == 0 else { break }
            guard let schemas else { return (carry + tag, stray) } // Raw text completion: never execute a call.
            if tag == "<tool_call>" {
                guard !schemas.isEmpty else { throw SplashToolFailure.disabled }
                guard callBody == nil else { throw SplashToolFailure.delimiter }
                guard calls.count < Self.maxCalls else { throw SplashToolFailure.tooMany }
                callBody = ""
            } else {
                guard tag == "</tool_call>", let body = callBody else { throw SplashToolFailure.delimiter }
                guard !body.contains("<think>"), !body.contains("</think>") else { throw SplashToolFailure.reasoning }
                calls.append(try parseCall(body)); callBody = nil
            }
        }
        return (carry, stray)
    }

    private mutating func appendCall(_ text: Substring) throws {
        guard (callBody?.utf8.count ?? 0) + text.utf8.count <= 128 * 1024 else { throw SplashToolFailure.tooLarge }
        callBody?.append(contentsOf: text)
    }

    mutating func finish(truncated: Bool) throws -> String {
        if callBody != nil && !truncated { throw SplashToolFailure.incomplete }
        return hidden == 0 && literalHidden == 0 && callBody == nil ? pending : ""
    }

    private func parseCall(_ text: String) throws -> SplashObject {
        var s = text[...]
        func skipSpace() { s = s.drop(while: { $0.isWhitespace }) }
        func take(_ tag: String) throws { guard s.hasPrefix(tag) else { throw SplashToolFailure.syntax }; s = s.dropFirst(tag.count) }
        func name(_ prefix: String) throws -> String {
            try take(prefix); guard let end = s.firstIndex(of: ">") else { throw SplashToolFailure.syntax }
            let n = String(s[..<end]); guard SplashChat.validName(n) else { throw SplashToolFailure.name }
            s = s[s.index(after: end)...]; return n
        }
        skipSpace(); let fn = try name("<function=")
        // A call to a tool that was not offered is the client's to refuse: it answers the model with
        // its own error and the turn goes on, where failing the whole reply ends the turn.
        // A private correction, unlike a normal turn, must actually replace the failed batch.
        if requireOffered && schemas?[fn] == nil { throw SplashToolFailure.unknown }
        let schema = schemas?[fn] ?? [:]
        let properties = schema["properties"] as? [String: SplashObject] ?? [:]
        var args = SplashObject()
        skipSpace()
        while !s.hasPrefix("</function>") {
            let key = try name("<parameter=")
            guard args[key] == nil else { throw SplashToolFailure.duplicate }
            guard let end = s.range(of: "</parameter>") else { throw SplashToolFailure.syntax }
            var val = s[..<end.lowerBound]
            if val.first == "\n" { val = val.dropFirst() }; if val.last == "\n" { val = val.dropLast() }
            if let t = properties[key]?["type"] as? String, t != "string" {
                guard let object = try? JSONSerialization.jsonObject(with: Data(val.utf8), options: .fragmentsAllowed) else { throw SplashToolFailure.json }
                guard Self.matches(object, type: t) else { throw SplashToolFailure.type }
                args[key] = object
            } else { args[key] = String(val) }
            if properties[key] == nil, schema["additionalProperties"] as? Bool == false { throw SplashToolFailure.extra }
            s = s[end.upperBound...]; skipSpace()
        }
        try take("</function>"); skipSpace()
        guard s.isEmpty else { throw SplashToolFailure.trailing }
        guard (schema["required"] as? [String] ?? []).allSatisfy({ args[$0] != nil }) else { throw SplashToolFailure.missing }
        let data = try JSONSerialization.data(withJSONObject: args, options: [.sortedKeys, .withoutEscapingSlashes])
        return ["type": "function", "id": "call_\(UUID().uuidString)", "function": ["name": fn, "arguments": String(decoding: data, as: UTF8.self)]]
    }

    private static func matches(_ value: Any, type: String) -> Bool {
        switch type {
        case "object": return value is SplashObject
        case "array": return value is [Any]
        case "null": return value is NSNull
        case "boolean": return (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        case "number", "integer":
            guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() else { return false }
            return type == "number" || n.doubleValue.rounded() == n.doubleValue
        default: return false
        }
    }
}
