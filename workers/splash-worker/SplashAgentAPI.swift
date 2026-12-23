import Foundation

// One instance per stateless request. Normalize to the same verified chat path;
// neither dialect has a second model session or executes tool calls here.
final class SplashAgentAPI {
    typealias Object = SplashObject
    typealias Event = (String, Object)
    private let messagesAPI: Bool
    let countOnly: Bool
    private var id = "", model = "", text = "", finish = ""
    private var textStarted = false, sequence = 0
    private var calls: [Int: Object] = [:]
    private let created = Int(Date().timeIntervalSince1970)

    init?(path: String) {
        switch path {
        case "/v1/messages", "/v1/messages/count_tokens": messagesAPI = true
        case "/v1/responses", "/v1/responses/input_tokens": messagesAPI = false
        default: return nil
        }
        countOnly = path.hasSuffix("tokens")
    }

    private func invalid(_ message: String) -> SplashHTTPError { SplashHTTPError(400, message) }
    private func part(_ block: Object, types: Set<String>, images: Bool) throws -> Object {
        guard let type = block["type"] as? String else { throw invalid("Missing content type") }
        if types.contains(type), let text = block["text"] as? String { return ["type": "text", "text": text] }
        if images, messagesAPI, type == "image" {
            guard let source = block["source"] as? Object, source["type"] as? String == "base64",
                  let mime = source["media_type"] as? String, let data = source["data"] as? String else {
                throw invalid("Expected a base64 image source")
            }
            return ["type": "image_url", "image_url": ["url": "data:\(mime);base64,\(data)"]]
        }
        if images, !messagesAPI, type == "input_image" { return block }
        throw invalid("Unsupported content block")
    }

    private func content(_ value: Any?, types: Set<String>, images: Bool = false, prefix: String = "") throws -> Any {
        if let value = value as? String { return prefix + value }
        guard let parts = value as? [Object] else { throw invalid("Expected text or content blocks") }
        var result: [Object] = prefix.isEmpty ? [] : [["type": "text", "text": prefix]]
        for block in parts { result.append(try part(block, types: types, images: images)) }
        return result
    }

    func normalize(_ payload: Object) throws -> Object {
        guard payload["previous_response_id"] as? String == nil, payload["conversation"] == nil,
              payload["background"] as? Bool != true, payload["store"] as? Bool != true else { throw invalid("Splash accepts stateless turns with explicit history only") }
        var result = payload, history: [Object] = []
        if let system = payload[messagesAPI ? "system" : "instructions"] {
            history.append(["role": "system", "content": try content(system, types: ["text"])])
        }
        if messagesAPI {
            guard let list = payload["messages"] as? [Object], !list.isEmpty else { throw invalid("Expected a messages array") }
            for message in list {
                guard let role = message["role"] as? String, ["user", "assistant"].contains(role) else { throw invalid("Invalid message role") }
                if let string = message["content"] as? String { history.append(["role": role, "content": string]); continue }
                guard let blocks = message["content"] as? [Object], !blocks.isEmpty else { throw invalid("Expected content blocks") }
                var parts: [Object] = [], toolCalls: [Object] = []
                func flush() {
                    if !parts.isEmpty || !toolCalls.isEmpty {
                        var m: Object = ["role": role, "content": parts]; if !toolCalls.isEmpty { m["tool_calls"] = toolCalls }
                        history.append(m); parts.removeAll(); toolCalls.removeAll()
                    }
                }
                for b in blocks {
                    switch b["type"] as? String {
                    case "text", "image": parts.append(try part(b, types: ["text"], images: role == "user"))
                    case "tool_use" where role == "assistant":
                        guard let key = b["id"] as? String, let name = b["name"] as? String, let args = b["input"] as? Object else { throw invalid("Invalid tool_use block") }
                        toolCalls.append(["type": "function", "id": key, "function": ["name": name, "arguments": args]])
                    case "tool_result" where role == "user":
                        guard let key = b["tool_use_id"] as? String else { throw invalid("Missing tool_use_id") }
                        flush()
                        let result = try content(b["content"] ?? "", types: ["text"], images: true,
                                                 prefix: b["is_error"] as? Bool == true ? "Tool error: " : "")
                        history.append(["role": "tool", "tool_call_id": key, "content": result])
                    case "thinking" where role == "assistant", "redacted_thinking" where role == "assistant": continue
                    default: throw invalid("Unsupported message content block")
                    }
                }
                flush()
            }
            if let thinking = payload["thinking"] as? Object {
                guard let kind = thinking["type"] as? String, ["enabled", "disabled"].contains(kind), thinking["budget_tokens"] == nil else { throw invalid("Fixed thinking budgets are not supported") }
                result["chat_template_kwargs"] = ["enable_thinking": kind == "enabled"]
            }
        } else if let input = payload["input"] as? String { history.append(["role": "user", "content": input]) }
        else if let list = payload["input"] as? [Object], !list.isEmpty {
            for item in list {
                switch item["type"] as? String ?? "message" {
                case "message":
                    guard let role = item["role"] as? String, ["system", "developer", "user", "assistant"].contains(role) else { throw invalid("Invalid input message role") }
                    history.append(["role": role, "content": try content(item["content"], types: ["input_text", "output_text", "text"], images: role == "user")])
                case "function_call":
                    guard let key = item["call_id"] as? String, let name = item["name"] as? String, let args = item["arguments"] as? String else { throw invalid("Invalid function_call item") }
                    let call: Object = ["id": key, "type": "function", "function": ["name": name, "arguments": args]]
                    if let last = history.indices.last, history[last]["role"] as? String == "assistant" {
                        var calls = history[last]["tool_calls"] as? [Object] ?? []; calls.append(call); history[last]["tool_calls"] = calls
                    } else { history.append(["role": "assistant", "content": "", "tool_calls": [call]]) }
                case "function_call_output":
                    guard let key = item["call_id"] as? String else { throw invalid("Missing call_id") }
                    history.append(["role": "tool", "tool_call_id": key, "content": try content(item["output"], types: ["input_text"], images: true)])
                case "reasoning": continue // no replay of hidden model state
                default: throw invalid("Unsupported Responses input item")
                }
            }
        } else { throw invalid("Expected text or an input array") }
        result["messages"] = history
        if let raw = payload["tools"] {
            guard let tools = raw as? [Object] else { throw invalid("Expected a tools array") }
            result["tools"] = try tools.map { tool -> Object in
                guard messagesAPI ? tool["type"] == nil || tool["type"] as? String == "custom" : tool["type"] as? String == "function", let name = tool["name"] as? String else { throw invalid("Only client-defined function tools are supported") }
                var fn: Object = ["name": name]; fn["description"] = tool["description"]; fn["parameters"] = tool[messagesAPI ? "input_schema" : "parameters"]; fn["strict"] = tool["strict"]
                return ["type": "function", "function": fn]
            }
        }
        if messagesAPI, let choice = payload["tool_choice"] as? Object { result["tool_choice"] = choice["type"] }
        if let max = payload["max_output_tokens"] { result["max_tokens"] = max }
        if let stops = payload["stop_sequences"] { result["stop"] = stops }
        if let format = (payload["text"] as? Object)?["format"] as? Object, format["type"] as? String != "text" { throw invalid("Structured responses are not supported") }
        for key in ["input", "system", "instructions", "max_output_tokens", "stop_sequences", "thinking", "text", "previous_response_id", "store", "background"] { result.removeValue(forKey: key) }
        return result
    }

    func count(_ n: Int) -> Object { messagesAPI ? ["input_tokens": n] : ["object": "response.input_tokens", "input_tokens": n] }
    private func stop(_ finish: String) -> String { finish == "tool_calls" ? "tool_use" : finish == "length" ? "max_tokens" : "end_turn" }
    private func block(_ content: String) -> Object { messagesAPI ? ["type": "text", "text": content] : ["type": "output_text", "text": content, "annotations": []] }
    private var messageID: String { "msg_" + id }
    private func messageItem(_ content: [Object], _ status: String) -> Object { ["type": "message", "id": messageID, "role": "assistant", "content": content, "status": status] }
    private func toolItem(_ call: Object) throws -> Object {
        guard let key = call["id"] as? String, let fn = call["function"] as? Object, let name = fn["name"] as? String, let args = fn["arguments"] as? String,
              let parsed = try? JSONSerialization.jsonObject(with: Data(args.utf8)) as? Object else { throw SplashHTTPError(500, "Malformed generated function call") }
        if messagesAPI { return ["type": "tool_use", "id": key, "name": name, "input": parsed] }
        return ["type": "function_call", "id": "fc_" + key, "call_id": key, "name": name, "arguments": args, "status": "completed"]
    }
    private func envelope(_ items: [Object], usage: Object, status: String) -> Object {
        let input = usage["prompt_tokens"] as? Int ?? 0, output = usage["completion_tokens"] as? Int ?? 0
        if messagesAPI { return ["id": messageID, "type": "message", "model": model, "role": "assistant", "content": items, "stop_reason": finish.isEmpty ? NSNull() as Any : stop(finish), "stop_sequence": NSNull(), "usage": ["input_tokens": input, "output_tokens": output]] }
        return ["object": "response", "id": "resp_" + id, "created_at": created, "model": model, "status": status, "output": items, "error": NSNull(), "incomplete_details": status == "incomplete" ? ["reason": "max_output_tokens"] as Any : NSNull(), "usage": ["input_tokens": input, "output_tokens": output, "total_tokens": input + output]]
    }
    private var status: String { finish == "length" ? "incomplete" : "completed" }
    func complete(_ openAI: Object) throws -> Object {
        guard let choice = (openAI["choices"] as? [Object])?.first, let m = choice["message"] as? Object, let reason = choice["finish_reason"] as? String, let usage = openAI["usage"] as? Object else { throw SplashHTTPError(500, "Missing completion metadata") }
        id = openAI["id"] as? String ?? UUID().uuidString; model = openAI["model"] as? String ?? ""; finish = reason
        let content = m["content"] as? String ?? ""; var items: [Object] = []
        if !content.isEmpty { items.append(messagesAPI ? block(content) : messageItem([block(content)], status)) }
        items += try (m["tool_calls"] as? [Object] ?? []).map(toolItem)
        return envelope(items, usage: usage, status: status)
    }
    private func event(_ type: String, _ fields: Object) -> Event {
        var obj = fields; obj["type"] = type
        if !messagesAPI { obj["sequence_number"] = sequence; sequence += 1 }
        return (type, obj)
    }
    /// A failure once the stream has begun, as the dialect's own error event.
    func failure(status: Int, message: String) -> Event {
        let kind = status == 503 ? "overloaded_error" : status < 500 ? "invalid_request_error" : "api_error"
        if messagesAPI { return ("error", ["type": "error", "error": ["type": kind, "message": message]]) }
        return event("error", ["code": status < 500 ? "invalid_request_error" : "server_error", "message": message, "param": NSNull()])
    }
    func start(id: String, model: String, promptTokens: Int) -> [Event] {
        self.id = id; self.model = model
        let response = envelope([], usage: ["prompt_tokens": promptTokens], status: "in_progress")
        if messagesAPI { return [event("message_start", ["message": response])] }
        return [event("response.created", ["response": response]), event("response.in_progress", ["response": response])]
    }
    func chunk(_ openAI: Object) throws -> [Event] {
        var out: [Event] = []
        if let choice = (openAI["choices"] as? [Object])?.first {
            let delta = choice["delta"] as? Object ?? [:]
            if let piece = delta["content"] as? String, !piece.isEmpty {
                if !textStarted {
                    if messagesAPI { out.append(event("content_block_start", ["index": 0, "content_block": block("")])) }
                    else {
                        out.append(event("response.output_item.added", ["output_index": 0, "item": messageItem([], "in_progress")]))
                        out.append(event("response.content_part.added", ["output_index": 0, "content_index": 0, "item_id": messageID, "part": block("")]))
                    }
                    textStarted = true
                }
                if messagesAPI { out.append(event("content_block_delta", ["index": 0, "delta": ["type": "text_delta", "text": piece]])) }
                else { text += piece; out.append(event("response.output_text.delta", ["output_index": 0, "content_index": 0, "item_id": messageID, "delta": piece])) }
            }
            for c in delta["tool_calls"] as? [Object] ?? [] {
                guard let index = c["index"] as? Int, (0..<128).contains(index) else { throw SplashHTTPError(500, "Invalid tool call index") }
                let old = calls[index] ?? [:], prior = old["function"] as? Object ?? [:], fn = c["function"] as? Object ?? [:]
                calls[index] = ["id": (old["id"] as? String ?? "") + (c["id"] as? String ?? ""), "function": ["name": (prior["name"] as? String ?? "") + (fn["name"] as? String ?? ""), "arguments": (prior["arguments"] as? String ?? "") + (fn["arguments"] as? String ?? "")]]
            }
            if let reason = choice["finish_reason"] as? String { finish = reason }
        }
        guard !finish.isEmpty, let usage = openAI["usage"] as? Object else { return out }
        var items: [Object] = []
        if textStarted {
            if messagesAPI { out.append(event("content_block_stop", ["index": 0])) }
            else {
                let item = messageItem([block(text)], status); items.append(item)
                out.append(event("response.output_text.done", ["output_index": 0, "content_index": 0, "item_id": messageID, "text": text]))
                out.append(event("response.content_part.done", ["output_index": 0, "content_index": 0, "item_id": messageID, "part": block(text)]))
                out.append(event("response.output_item.done", ["output_index": 0, "item": item]))
            }
        }
        for (i, key) in calls.keys.sorted().enumerated() {
            let index = i + (textStarted ? 1 : 0), item = try toolItem(calls[key]!), args = (calls[key]?["function"] as? Object)?["arguments"] as? String ?? "{}"
            if messagesAPI {
                var empty = item; empty["input"] = Object()
                out.append(event("content_block_start", ["index": index, "content_block": empty]))
                out.append(event("content_block_delta", ["index": index, "delta": ["type": "input_json_delta", "partial_json": args]]))
                out.append(event("content_block_stop", ["index": index]))
            } else {
                var started = item; started["arguments"] = ""; started["status"] = "in_progress"
                let itemID = item["id"] as! String
                out.append(event("response.output_item.added", ["output_index": index, "item": started]))
                out.append(event("response.function_call_arguments.delta", ["output_index": index, "item_id": itemID, "delta": args]))
                out.append(event("response.function_call_arguments.done", ["output_index": index, "item_id": itemID, "arguments": args, "name": item["name"]!]))
                out.append(event("response.output_item.done", ["output_index": index, "item": item])); items.append(item)
            }
        }
        if messagesAPI {
            out.append(event("message_delta", ["delta": ["stop_reason": stop(finish), "stop_sequence": NSNull()], "usage": ["output_tokens": usage["completion_tokens"] ?? 0]]))
            out.append(event("message_stop", [:]))
        } else { out.append(event("response." + status, ["response": envelope(items, usage: usage, status: status)])) }
        return out
    }
}
