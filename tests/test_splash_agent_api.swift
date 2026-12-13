import Foundation

@main enum SplashAgentChecks {
    typealias Object = SplashObject
    static func main() throws {
        for anthropic in [true, false] {
            let api = SplashAgentAPI(path: anthropic ? "/v1/messages" : "/v1/responses")!
            let body: Object = anthropic ? ["messages": [
                ["role": "assistant", "content": [["type": "thinking", "thinking": "PRIVATE"], ["type": "tool_use", "id": "k", "name": "get", "input": ["x": 1]]]],
                ["role": "user", "content": [["type": "tool_result", "tool_use_id": "k", "content": "seven"]]]
            ]] : ["input": [["type": "reasoning", "summary": "PRIVATE"], ["type": "function_call", "call_id": "k", "name": "get", "arguments": "{\"x\":1}"], ["type": "function_call_output", "call_id": "k", "output": "seven"]]]
            let history = try SplashChat(api.normalize(body)).messages
            precondition(history.count == 2 && history.last?["tool_call_id"] as? String == "k" && history.last?["content"] as? String == "seven")
            precondition(!String(describing: history).contains("PRIVATE"))
            let start = api.start(id: "1", model: "bench", promptTokens: 13)
            precondition(start.first?.0 == (anthropic ? "message_start" : "response.created"))
            func chunk(_ delta: Object, _ finish: Any = NSNull()) throws -> [(String, Object)] {
                try api.chunk(["choices": [["delta": delta, "finish_reason": finish]]])
            }
            let text = try chunk(["content": "visible", "reasoning_content": "PRIVATE"])
            precondition(!String(describing: text).contains("PRIVATE") && text.last?.0 == (anthropic ? "content_block_delta" : "response.output_text.delta"))
            _ = try chunk(["tool_calls": [["index": 0, "id": "k", "function": ["name": "get", "arguments": "{\"x\":" ]]]])
            _ = try chunk(["tool_calls": [["index": 0, "function": ["arguments": "1}"]]]], "tool_calls")
            let end = try api.chunk(["choices": [], "usage": ["prompt_tokens": 13, "completion_tokens": 11]])
            if anthropic {
                let delta = end.first(where: { $0.0 == "message_delta" })!.1
                precondition((delta["delta"] as? Object)?["stop_reason"] as? String == "tool_use" && (delta["usage"] as? Object)?["output_tokens"] as? Int == 11)
                precondition(end.last?.0 == "message_stop")
            } else {
                let response = end.last?.1["response"] as! Object, items = response["output"] as! [Object]
                precondition(end.last?.0 == "response.completed" && items.count == 2 && items[1]["call_id"] as? String == "k" && items[1]["arguments"] as? String == "{\"x\":1}")
                precondition((response["usage"] as? Object)?["total_tokens"] as? Int == 24)
            }
            var unsupported = body; unsupported["tools"] = [["type": "web_search"]]
            do { _ = try api.normalize(unsupported); fatalError("accepted a server-owned tool") } catch let error as SplashHTTPError { precondition(error.status == 400) }
        }
        // A failure after the stream has begun is each dialect's own error event.
        let refused = SplashAgentAPI(path: "/v1/messages")!.failure(status: 400, message: "too long")
        precondition(refused.0 == "error" && refused.1["type"] as? String == "error")
        precondition((refused.1["error"] as? Object)?["type"] as? String == "invalid_request_error" && (refused.1["error"] as? Object)?["message"] as? String == "too long")
        precondition((SplashAgentAPI(path: "/v1/messages")!.failure(status: 503, message: "busy").1["error"] as? Object)?["type"] as? String == "overloaded_error")
        let responses = SplashAgentAPI(path: "/v1/responses")!
        _ = responses.start(id: "r", model: "m", promptTokens: 1)
        let stopped = responses.failure(status: 500, message: "engine stopped")
        precondition(stopped.0 == "error" && stopped.1["type"] as? String == "error" && stopped.1["code"] as? String == "server_error")
        precondition(stopped.1["message"] as? String == "engine stopped" && stopped.1["sequence_number"] as? Int == 2)
        print("Splash agent history, tools, streaming, usage and error events passed")
    }
}
