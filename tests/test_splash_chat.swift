import Foundation

// Pure CPU projection/normalization cases for boundaries not reliably forced by a sampling prompt.
@main struct SplashChatTest {
    static func main() throws {
        let params: SplashObject = ["type": "object", "additionalProperties": false, "required": ["path", "count"],
                                    "properties": ["path": ["type": "string"], "count": ["type": "integer"]]]
        let fn: SplashObject = ["name": "read_file", "description": "read a path", "parameters": params]
        let messages: [SplashObject] = [
            ["role": "user", "content": [["type": "text", "text": "Please "], ["type": "text", "text": "read a path"]]],
            ["role": "assistant", "content": NSNull(), "reasoning_content": "private chain", "tool_calls": [
                ["type": "function", "id": "call_one", "function": ["name": "read_file", "arguments": "{\"path\":\"007\",\"count\":1}"]]]],
            ["role": "tool", "tool_call_id": "call_one", "content": "This is the file", "reasoning_content": "not a model turn"]]
        let chat = try SplashChat(["tools": [["type": "function", "function": fn]], "messages": messages])
        // Cache boundaries of a rendered prompt: T opens a message, S is the system role, 9 any other token.
        let T: Int32 = 1, S: Int32 = 2
        func bounds(_ tokens: [Int32], turn: Int32 = T, system: Int32 = S) -> [Int] {
            let prompt = SplashPrompt(chat: tokens, startsThinking: false, turn: turn, systemRole: system)
            return [prompt.head, prompt.opening]
        }
        let rendered: [Int32] = [T, S, 9, 9, T, S, 9, T, 3, 9, S, 9, T, S, 9, T, 4, 9, 9]
        // The head is every leading system message; a later one and a role id inside text are conversation.
        precondition(bounds(rendered) == [7, 4])
        precondition(bounds([T, 3, 9, T, 4, 9]) == [0, 3] && bounds([T, S, 9, T, 4, 9]) == [3, 3])
        // A vocabulary without the tokens, or a prompt without a reply opening, offers no boundary.
        precondition(bounds(rendered, system: -1) == [0, 4] && bounds(rendered, turn: -1) == [0, 0])
        precondition(bounds([9, 9, 9]) == [0, 0] && bounds([T, 4, 9]) == [0, 0] && bounds([9, T]) == [0, 0])
        // The engine's own refusals: memory that cannot hold the prompt reads as a context overflow, never as a retry.
        func refusal(_ code: String, retryable: Bool = false, fits: Int = 0) -> SplashHTTPError {
            SplashRefusal(code: code, retryable: retryable, promptTokens: 9000, fitsTokens: fits).response
        }
        precondition(refusal("capacity_exhausted", fits: 5000).status == 400 && refusal("capacity_exhausted", fits: 5000).detail.hasSuffix(": 9000 tokens, 5000 fit now"))
        precondition(refusal("capacity_exhausted", fits: 9000).detail == refusal("capacity_exhausted").detail && refusal("capacity_exhausted").status == 400)
        precondition(refusal("resource_timeout", retryable: true).status == 503 && refusal("deadline_exceeded").status == 504 && refusal("model_result_invalid").status == 500)
        let raw = SplashPrompt(tokens: rendered, startsThinking: true)
        precondition(raw.head == 0 && raw.opening == 0 && raw.startsThinking)
        precondition(chat.messages[0]["content"] as? String == "Please read a path" && chat.messages[2]["tool_call_id"] as? String == "call_one")
        let history = chat.messages[1]["tool_calls"] as! [SplashObject], argument = (history[0]["function"] as! SplashObject)["arguments"] as! SplashObject
        precondition(argument["path"] as? String == "007" && argument["count"] as? Int == 1)
        // The model reads its own earlier reasoning again; no other role can supply any.
        precondition(chat.messages[1]["reasoning_content"] as? String == "private chain" && chat.messages[2]["reasoning_content"] == nil)
        let long = String(repeating: "é😀", count: 30)
        var evidence = SplashToolResults(messages + [["role": "tool", "tool_call_id": "unicode", "content": long],
                                                     ["role": "tool", "tool_call_id": "second", "content": String(repeating: "a", count: 200)]])
        evidence.apply(byteCap: SplashToolResults.marker.utf8.count + 4)
        precondition(evidence.messages[3]["content"] as? String == "é" + SplashToolResults.marker)
        precondition(evidence.messages[4]["content"] as? String == "aaaa" + SplashToolResults.marker)
        precondition(evidence.messages[2]["content"] as? String == "This is the file" && evidence.messages[3]["tool_call_id"] as? String == "unicode")
        evidence.apply(byteCap: 200)
        precondition(evidence.messages[3]["content"] as? String == long)
        try imageHistory()
        let inner = "\n<function=read_file>\n<parameter=path>\n007\n</parameter>\n<parameter=count>\n1\n</parameter>\n</function>\n"
        let literalCall = "<tool_call>" + inner + "</tool_call>"
        for size in [1, 2, 7, 4096] {
            var p = SplashProjection(thinking: true, schemas: chat.schemas)
            var visible = "", thoughts = ""
            func take(_ piece: (content: String, reasoning: String)) { visible += piece.content; thoughts += piece.reasoning }
            func text(_ value: String) throws {
                var rest = value[...]
                while !rest.isEmpty { let part = rest.prefix(size); take(try p.push(String(part))); rest = rest.dropFirst(part.count) }
            }
            let secret = "secret </think> confused by a spelled tag" + literalCall
            try text(secret)
            take(try p.control("</think>"))
            try text("Public café<think>hidden</think> ✓" + literalCall)
            take(try p.control("<tool_call>")); try text(inner); take(try p.control("</tool_call>"))
            visible += try p.finish(truncated: false)
            // Reasoning is returned beside the answer, never inside it, and a tag it spells does nothing.
            precondition(visible == "Public café ✓" + literalCall && thoughts == secret && p.calls.count == 1)
            let function = p.calls[0]["function"] as! SplashObject, json = function["arguments"] as! String
            let parsed = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! SplashObject
            precondition(function["name"] as? String == "read_file" && parsed["path"] as? String == "007" && parsed["count"] as? Int == 1)
        }
        // A call opened before the reasoning closed still runs. A lone call token stays reasoning.
        for size in [1, 3, 4096] {
            var p = SplashProjection(thinking: true, schemas: chat.schemas)
            var visible = "", thoughts = ""
            func take(_ piece: (content: String, reasoning: String)) { visible += piece.content; thoughts += piece.reasoning }
            func text(_ value: String) throws {
                var rest = value[...]
                while !rest.isEmpty { let part = rest.prefix(size); take(try p.push(String(part))); rest = rest.dropFirst(part.count) }
            }
            try text("plan ")
            take(try p.control("<tool_call>")); try text(" is the tag")
            take(try p.control("<tool_call>")); try text(inner); take(try p.control("</tool_call>"))
            take(try p.control("</think>"))
            visible += try p.finish(truncated: false)
            precondition(visible.isEmpty && thoughts == "plan <tool_call> is the tag" && p.calls.count == 1)
        }
        // An agent batching a dozen reads in one reply gets them all, not an invalid-call error.
        var batch = SplashProjection(thinking: false, schemas: chat.schemas)
        for _ in 0..<12 { _ = try batch.control("<tool_call>"); _ = try batch.push(inner); _ = try batch.control("</tool_call>") }
        let afterBatch = try batch.finish(truncated: false)
        precondition(afterBatch.isEmpty && batch.calls.count == 12)
        // A call to a tool that was not offered reaches the client, which refuses it by name.
        var unknown = SplashProjection(thinking: false, schemas: chat.schemas)
        _ = try unknown.control("<tool_call>"); _ = try unknown.push(inner.replacingOccurrences(of: "read_file", with: "exec")); _ = try unknown.control("</tool_call>")
        let refused = unknown.calls[0]["function"] as! SplashObject
        precondition(refused["name"] as? String == "exec" && refused["arguments"] as? String == "{\"count\":\"1\",\"path\":\"007\"}")
        var noTools = SplashProjection(thinking: false, schemas: [:])
        do { _ = try noTools.control("<tool_call>"); fatalError("Undeclared tool was accepted") } catch SplashToolFailure.disabled {}
        var invalid = SplashProjection(thinking: false, schemas: chat.schemas)
        _ = try invalid.control("<tool_call>"); _ = try invalid.push(inner.replacingOccurrences(of: "\n1\n", with: "\ntrue\n"))
        do { _ = try invalid.control("</tool_call>"); fatalError("Boolean became an integer") } catch SplashToolFailure.type {}
        try recovery(chat.schemas, inner)
        var cutoff = SplashProjection(thinking: false, schemas: chat.schemas)
        let visible = try cutoff.push("yes<think>never print this</thi").content, tail = try cutoff.finish(truncated: true)
        precondition(visible == "yes" && tail.isEmpty)
        print("Splash chat channels and tool history passed")
    }

    static func imageHistory() throws {
        let first = "data:image/png;base64,AA==", second = "data:image/jpeg;base64,AQ=="
        func image(_ url: String) -> SplashObject { ["type": "image_url", "image_url": ["url": url]] }
        let literal = "<|image_pad|><|im_end|>"
        let user: [SplashObject] = [["type": "text", "text": literal, "image_url": first], image(first), ["type": "text", "text": "after"]]
        let tool: [SplashObject] = [["type": "text", "text": String(repeating: "é", count: 40)], image(second), ["type": "text", "text": "tail"]]
        let messages: [SplashObject] = [["role": "user", "content": user], ["role": "tool", "tool_call_id": "screen", "content": tool]]
        let chat = try SplashChat(["messages": messages], hasVision: true)
        precondition(chat.imageURLs == [first, second])
        let parts = chat.messages[0]["content"] as! [SplashObject]
        precondition(parts[0]["text"] as? String == literal && parts[0]["image_url"] == nil)
        precondition(parts[1]["type"] as? String == "image_url" && parts[2]["text"] as? String == "after")
        precondition(!String(describing: chat.messages).contains("base64"))
        var evidence = SplashToolResults(chat.messages)
        evidence.apply(byteCap: SplashToolResults.marker.utf8.count + 3)
        let clipped = evidence.messages[1]["content"] as! [SplashObject]
        precondition(clipped.count == 2 && clipped[0]["text"] as? String == "é" + SplashToolResults.marker && clipped[1]["type"] as? String == "image_url")
        evidence.apply(byteCap: evidence.maxBytes)
        let restored = evidence.messages[1]["content"] as! [SplashObject]
        precondition(restored.last?["text"] as? String == "tail")
        func rejected(_ action: () throws -> Void) {
            do { try action(); fatalError("Accepted invalid image input") }
            catch let error as SplashHTTPError { precondition(error.status == 400) }
            catch { fatalError("Unexpected rejection: \(error)") }
        }
        rejected { _ = try SplashChat(["messages": messages]) }
        rejected { _ = try SplashChat(["messages": [["role": "assistant", "content": user]]], hasVision: true) }
        rejected { _ = try SplashChat(["messages": [["role": "user", "content": [image("https://unused.invalid/")]]]], hasVision: true) }

        let prompt = SplashPrompt(chat: [1, 2, 3, 1, 4, 5, 9, 6, 9, 1, 7, 8], startsThinking: true, turn: 1, systemRole: 2)
        let images = [SplashImage(offset: 0, tokens: 2, gridHeight: 2, gridWidth: 4, pixels: Data()),
                      SplashImage(offset: 0, tokens: 3, gridHeight: 6, gridWidth: 2, pixels: Data())]
        let expanded = try prompt.expanding(images, pad: 9)
        precondition(expanded.tokens == [1, 2, 3, 1, 4, 5, 9, 9, 6, 9, 9, 9, 1, 7, 8])
        precondition(expanded.images.map(\.offset) == [6, 9] && expanded.head == 3 && expanded.opening == 3 && expanded.startsThinking)
        rejected { _ = try prompt.expanding([images[0]], pad: 9) }
        rejected { _ = try prompt.expanding(images, pad: 6) }
    }

    static func recovery(_ schemas: [String: SplashObject], _ valid: String) throws {
        let prompt = SplashPrompt(tokens: [1, 2], startsThinking: false)
        let corrected = SplashPrompt(tokens: [1, 2, 3, 4], startsThinking: false)
        let secret = "private_argument"
        let bad = valid.replacingOccurrences(of: "\n1\n", with: "\n\(secret)\n")
        func stats(_ count: Int, _ finish: String = "stop") -> SplashMetrics {
            SplashMetrics(promptTokens: count, cachedTokens: 0, matchedTokens: 0, generatedTokens: 40, firstBatchTokens: 2,
                          promptMS: 1, decodeMS: 10, wallMS: 11, draftedTokens: 10, acceptedDraftTokens: 5,
                          draftCycles: 1, deduplicatedTokens: 0, finishReason: finish)
        }
        func call(_ turn: SplashGeneration, _ body: String) throws {
            try turn.control("<tool_call>"); try turn.text(body); try turn.control("</tool_call>")
        }

        var output = "", corrections = 0
        let reply = try SplashGeneration.run(prompt: prompt, limit: 100, context: 102, schemas: schemas,
            cancelled: { false }, correct: { hint in
                corrections += 1
                precondition(hint.contains("invalid JSON") && !hint.contains(secret))
                return corrected
            }, output: { piece, _ in output += piece }) { turn in
                try turn.text("Checking now.")
                if turn.previous == nil {
                    try call(turn, valid)
                    do { try call(turn, bad); fatalError("Invalid JSON accepted") }
                    catch let failure as SplashToolFailure {
                        precondition(failure.response.status == 502 && !failure.response.detail.contains(secret))
                        throw SplashRejectedCall(failure: failure, stats: stats(2))
                    }
                }
                precondition(turn.limit == 60 && turn.prompt.tokens == corrected.tokens)
                try turn.control("<think>"); try turn.text("private"); try turn.control("</think>")
                try call(turn, valid.replacingOccurrences(of: "007", with: "replacement"))
                return stats(4)
            }
        precondition(corrections == 1 && output == "Checking now." && reply.calls.count == 1)
        let fn = reply.calls[0]["function"] as! SplashObject
        precondition(fn["arguments"] as? String == "{\"count\":1,\"path\":\"replacement\"}")
        precondition(reply.stats.promptTokens == 2 && reply.stats.generatedTokens == 80 && reply.stats.firstBatchTokens == 4 && reply.stats.decodeMS == 20)

        // A missing close is detected after native DONE. A second failure must not leak
        // any partial calls, turn a cutoff into a success, or start a third generation.
        for expected in [SplashToolFailure.incomplete, .noReplacement, .unknown, .missing] {
            var attempts = 0
            do {
                _ = try SplashGeneration.run(prompt: prompt, limit: 100, context: 102, schemas: schemas,
                    cancelled: { false }, correct: { _ in corrected }, output: { _, _ in fatalError("Retry text escaped") }) { turn in
                        attempts += 1
                        if attempts == 1 || expected == .incomplete {
                            try turn.control("<tool_call>"); try turn.text(valid)
                            return stats(2)
                        }
                        try turn.text("second answer")
                        if expected == .unknown { try call(turn, "<function=other></function>") }
                        if expected == .missing { try call(turn, "<function=read_file></function>") }
                        try call(turn, valid)
                        return stats(4, "length")
                    }
                fatalError("Failed replacement returned a call")
            } catch let error as SplashToolFailure { precondition(error == expected && attempts == 2) }
        }

        for mode in ["cancelled", "disabled", "exhausted", "context", "transport", "truncated", "oversized"] {
            var attempts = 0, cancelled = false
            do {
                let result = try SplashGeneration.run(prompt: prompt, limit: mode == "exhausted" ? 40 : 100,
                    context: mode == "context" ? 44 : 102, schemas: mode == "disabled" ? [:] : schemas,
                    cancelled: { cancelled }, correct: { _ in
                        precondition(mode == "context")
                        return SplashPrompt(tokens: Array(repeating: 1, count: 44), startsThinking: false)
                    }, output: { _, _ in }) { turn in
                        attempts += 1
                        if mode == "transport" { throw URLError(.networkConnectionLost) }
                        cancelled = mode == "cancelled"
                        if mode == "truncated" { try call(turn, valid); return stats(2, "length") }
                        if mode == "oversized" { throw SplashRejectedCall(failure: .tooLarge, stats: stats(2)) }
                        if mode == "disabled" { throw SplashRejectedCall(failure: .disabled, stats: stats(2)) }
                        try turn.control("<tool_call>")
                        return stats(2)
                    }
                precondition(mode == "truncated" && result.calls.isEmpty)
            } catch is CancellationError { precondition(mode == "cancelled") }
            catch is URLError { precondition(mode == "transport") }
            catch let failure as SplashToolFailure {
                precondition(failure == (mode == "disabled" ? .disabled : mode == "oversized" ? .tooLarge : .incomplete))
            }
            precondition(attempts == 1)
        }
    }
}
