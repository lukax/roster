import Foundation

// Look only at the trailing six completed rounds in the incoming request. No session keys,
// model state, or tool output survive the check. Unknown or incomplete histories pass through.
enum RouterToolLoop {
    private typealias Object = [String: Any]
    private static let threshold = 6
    // Labels clients and models attach for display. A loop that only renumbers
    // a title ("check v122" → "v123") still repeats the same operation.
    private static let descriptiveKeys: Set<String> = ["i", "intent", "title", "description", "label"]

    static func detected(path: String, payload: [String: Any]) -> Bool {
        let key: String
        switch path {
        case "/v1/chat/completions", "/v1/messages": key = "messages"
        case "/v1/responses": key = "input"
        default: return false
        }
        guard let history = payload[key] as? [Any], history.count >= threshold * 2 else { return false }
        var cursor = history.count
        func last() -> Object? { cursor > 0 ? history[cursor - 1] as? Object : nil }
        var baseline: [Data]?
        for _ in 0..<threshold {
            if let tail = last(), isLoopNotice(tail) { cursor -= 1 }
            var results: [String: Any] = [:], signatures: [Data] = []
            func result(_ id: Any?, _ value: Any?) -> Bool {
                guard let id = id as? String, !id.isEmpty, let value, results[id] == nil else { return false }
                results[id] = value
                return true
            }
            func call(_ id: Any?, _ name: Any?, _ arguments: Any?) -> Bool {
                guard let name = name as? String, !name.isEmpty, name != "wait", name != "poll",
                      let id = id as? String, let output = results.removeValue(forKey: id), let arguments else { return false }
                var args: Object
                if let obj = arguments as? Object { args = obj }
                else if let text = arguments as? String, let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? Object { args = obj }
                else { return false }
                for key in descriptiveKeys { args.removeValue(forKey: key) }
                guard let signature = try? JSONSerialization.data(withJSONObject: [name, args, output] as [Any], options: .sortedKeys) else { return false }
                signatures.append(signature)
                return true
            }
            switch path {
            case "/v1/chat/completions":
                while let item = last(), item["role"] as? String == "tool" {
                    guard result(item["tool_call_id"], item["content"]) else { return false }; cursor -= 1
                }
                guard let item = last(), item["role"] as? String == "assistant", let calls = item["tool_calls"] as? [Object] else { return false }
                for c in calls {
                    guard c["type"] as? String == "function", let fn = c["function"] as? Object,
                          call(c["id"], fn["name"], fn["arguments"]) else { return false }
                }
                cursor -= 1
            case "/v1/messages":
                guard let user = last(), user["role"] as? String == "user", let blocks = user["content"] as? [Object] else { return false }
                for b in blocks {
                    guard b["type"] as? String == "tool_result", let content = b["content"],
                          result(b["tool_use_id"], [b["is_error"] ?? false, content]) else { return false }
                }
                cursor -= 1
                guard let item = last(), item["role"] as? String == "assistant", let uses = item["content"] as? [Object] else { return false }
                for use in uses where use["type"] as? String == "tool_use" {
                    guard call(use["id"], use["name"], use["input"]) else { return false }
                }
                cursor -= 1
            default: // Responses API: a batch of function calls followed by their outputs.
                while let item = last(), item["type"] as? String == "function_call_output" {
                    guard result(item["call_id"], item["output"]) else { return false }; cursor -= 1
                }
                while let item = last(), item["type"] as? String == "function_call" {
                    guard call(item["call_id"], item["name"], item["arguments"]) else { return false }; cursor -= 1
                }
                while let item = last(), item["type"] as? String == "reasoning" || item["role"] as? String == "assistant" { cursor -= 1 }
            }
            guard !signatures.isEmpty, results.isEmpty else { return false }
            if let baseline { guard signatures == baseline else { return false } }
            else { baseline = signatures }
        }
        return true
    }

    // omp serializes its own corrective notice as a user message. Never skip a mixed
    // message (e.g. a notice followed by a human instruction), or other user text.
    private static func isLoopNotice(_ message: Object) -> Bool {
        guard message["role"] as? String == "user" else { return false }
        let text: String
        if let value = message["content"] as? String { text = value }
        else if let parts = message["content"] as? [Object], parts.count == 1,
                let kind = parts[0]["type"] as? String, ["text", "input_text"].contains(kind),
                let value = parts[0]["text"] as? String { text = value }
        else { return false }
        return text.hasPrefix("<system-interrupt reason=\"tool_call_loop_detected\">\n") && text.hasSuffix("\n</system-interrupt>")
    }
}
