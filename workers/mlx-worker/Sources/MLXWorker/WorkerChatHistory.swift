import Foundation
import MLX
import MLXLMCommon

// JSONSerialization bridges both booleans and numbers through NSNumber. A Swift
// `as? Bool` check alone would turn numeric arguments 0 and 1 into booleans.
func templateValue(_ json: Any) -> any Sendable {
    if let s = json as? String { return s }
    if let n = json as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue }
        if CFNumberIsFloatType(n) { return n.doubleValue }
        if let i = n as? Int { return i }
        return n.uint64Value
    }
    if let array = json as? [Any] { return array.map(templateValue) }
    if let object = json as? [String: Any] { return object.mapValues(templateValue) }
    return Optional<String>.none // JSON null, rendered as Jinja none
}

struct RawChatMessage: Sendable {
    let role: Chat.Message.Role
    var content: String
    var toolCalls: [MLXLMCommon.Message] = []
    var toolCallID: String?
    var name: String?
    var isError: Bool?

    private var templateMessage: MLXLMCommon.Message {
        var message: MLXLMCommon.Message = ["role": role.rawValue, "content": content]
        if !toolCalls.isEmpty { message["tool_calls"] = toolCalls }
        if let toolCallID { message["tool_call_id"] = toolCallID }
        if let name { message["name"] = name }
        if let isError { message["is_error"] = isError }
        return message
    }

    static func prepare(_ messages: [Self], tools: [MLXLMCommon.Message]?, in context: ModelContext) async throws -> LMInput {
        if messages.contains(where: { !$0.toolCalls.isEmpty || $0.role == .tool }) {
            // Chat.Message has no call fields. Apply the template directly: the LLM
            // processor's missing-template fallback silently concatenates only content.
            let tokens = try context.tokenizer.applyChatTemplate(messages: messages.map(\.templateMessage), tools: tools)
            return LMInput(tokens: MLXArray(tokens))
        }
        let chat = messages.map { Chat.Message(role: $0.role, content: $0.content) }
        return try await context.processor.prepare(input: UserInput(chat: chat, tools: tools))
    }

    private static func text(_ content: Any?) -> String {
        if let string = content as? String { return string }
        let parts = content as? [[String: Any]] ?? []
        return parts.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    static func parse(_ raw: [[String: Any]], responses: Bool = false) throws -> [Self] {
        var history: [Self] = []
        var names: [String: String] = [:]

        func call(id: Any?, name: Any?, arguments: Any?) throws -> MLXLMCommon.Message {
            guard let id = id as? String, !id.isEmpty, let name = name as? String, !name.isEmpty else {
                throw WorkerRequestError(status: 400, message: "Tool call history requires a call ID and function name")
            }
            let input: Any?
            if let string = arguments as? String {
                input = try? JSONSerialization.jsonObject(with: Data(string.utf8))
            } else { input = arguments }
            guard let object = input as? [String: Any] else {
                throw WorkerRequestError(status: 400, message: "Tool call arguments must be a JSON object")
            }
            names[id] = name
            let function: MLXLMCommon.Message = ["name": name, "arguments": object.mapValues(templateValue)]
            return ["id": id, "type": "function", "function": function]
        }

        func result(id: Any?, content: Any?, name: String? = nil, isError: Bool? = nil) throws -> Self {
            guard let id = id as? String, !id.isEmpty else {
                throw WorkerRequestError(status: 400, message: "Tool result history requires a call ID")
            }
            return Self(role: .tool, content: text(content), toolCallID: id, name: name ?? names[id], isError: isError)
        }

        for msg in raw {
            if responses, let type = msg["type"] as? String {
                if type == "function_call" {
                    let entry = try call(id: msg["call_id"], name: msg["name"], arguments: msg["arguments"])
                    if history.last?.role != .assistant { history.append(Self(role: .assistant, content: "")) }
                    history[history.count - 1].toolCalls.append(entry)
                    continue
                } else if type == "function_call_output" {
                    history.append(try result(id: msg["call_id"], content: msg["output"]))
                    continue
                }
            }
            guard let roleName = msg["role"] as? String else { continue }
            let role = Chat.Message.Role(rawValue: roleName) ?? .user
            if role == .tool {
                history.append(try result(id: msg["tool_call_id"], content: msg["content"], name: msg["name"] as? String))
                continue
            }
            var message = Self(role: role, content: "")
            if let calls = msg["tool_calls"], !(calls is NSNull), role == .assistant {
                guard let array = calls as? [[String: Any]] else {
                    throw WorkerRequestError(status: 400, message: "Expected an array of tool calls")
                }
                for item in array {
                    let fn = item["function"] as? [String: Any]
                    message.toolCalls.append(try call(id: item["id"], name: fn?["name"], arguments: fn?["arguments"]))
                }
            }
            if let blocks = msg["content"] as? [[String: Any]] {
                var texts: [String] = []
                for block in blocks {
                    switch (role, block["type"] as? String) {
                    case (.assistant, "tool_use"):
                        message.toolCalls.append(try call(id: block["id"], name: block["name"], arguments: block["input"]))
                    case (.user, "tool_result"):
                        if !texts.isEmpty {
                            history.append(Self(role: .user, content: texts.joined(separator: "\n")))
                            texts.removeAll(keepingCapacity: true)
                        }
                        history.append(try result(id: block["tool_use_id"], content: block["content"], isError: block["is_error"] as? Bool))
                    default:
                        if let text = block["text"] as? String { texts.append(text) }
                    }
                }
                guard !texts.isEmpty || !message.toolCalls.isEmpty else { continue }
                message.content = texts.joined(separator: "\n")
            } else if let string = msg["content"] as? String {
                message.content = string
            } else if message.toolCalls.isEmpty { continue }
            history.append(message)
        }
        return history
    }
}
