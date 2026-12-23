import Foundation

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        fputs("test_autopilot FAILED: \(message)\n", stderr)
        exit(1)
    }
}

@main struct TestAutopilot {
    static func main() throws {
        // 1. TierClassifier positive matches (Anthropic + OpenAI/Codex)
        let haiku = TierClassifier.classify(model: "claude-haiku-4-5-20251001", path: "/v1/messages")
        expect(haiku?.tier == .fast && haiku?.upstream == .anthropic, "haiku should classify as fast/anthropic")
        let sonnet = TierClassifier.classify(model: "claude-sonnet-4-6", path: "/v1/messages")
        expect(sonnet?.tier == .code && sonnet?.upstream == .anthropic, "sonnet should classify as code/anthropic")
        let opus = TierClassifier.classify(model: "claude-opus-4-6", path: "/v1/messages")
        expect(opus?.tier == .deep && opus?.upstream == .anthropic, "opus should classify as deep/anthropic")

        let mini = TierClassifier.classify(model: "gpt-5-mini", path: "/v1/responses")
        expect(mini?.tier == .fast && mini?.upstream == .openai, "gpt-5-mini should classify as fast/openai")
        let o4mini = TierClassifier.classify(model: "o4-mini-2025-04-16", path: "/v1/responses")
        expect(o4mini?.tier == .fast && o4mini?.upstream == .openai, "o4-mini should classify as fast/openai")
        let codex = TierClassifier.classify(model: "gpt-5.3-codex", path: "/v1/responses")
        expect(codex?.tier == .code && codex?.upstream == .openai, "gpt-5.3-codex should classify as code/openai")
        let o3pro = TierClassifier.classify(model: "o3-pro", path: "/v1/responses")
        expect(o3pro?.tier == .deep && o3pro?.upstream == .openai, "o3-pro should classify as deep/openai")

        // 2. TierClassifier negative matches (must never hijack arbitrary unknown names)
        for unknown in ["missing", "Twin", "unknown", "", "   ", "my-custom-llama", "qwen4"] {
            expect(TierClassifier.classify(model: unknown, path: "/v1/chat/completions") == nil,
                   "unexpected classification for \(unknown)")
        }

        // 3. @frontier manual escalation extraction + prefix stripping
        let chatPayload: [String: Any] = [
            "model": "roster/code",
            "messages": [["role": "user", "content": "@frontier Solve this race condition."]]
        ]
        let fChat = TierClassifier.extractFrontierEscalation(path: "/v1/chat/completions", payload: chatPayload)
        let fChatMsgs = fChat.strippedPayload["messages"] as? [[String: Any]]
        expect(fChat.triggered && (fChatMsgs?.first?["content"] as? String) == "Solve this race condition.",
               "@frontier chat extraction failed")

        let msgPayload: [String: Any] = [
            "model": "claude-sonnet-4-6",
            "messages": [["role": "user", "content": [["type": "text", "text": "@frontier   Check the lock"]]]]
        ]
        let fMsg = TierClassifier.extractFrontierEscalation(path: "/v1/messages", payload: msgPayload)
        let fMsgBlocks = ((fMsg.strippedPayload["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        expect(fMsg.triggered && (fMsgBlocks?.first?["text"] as? String) == "Check the lock",
               "@frontier messages extraction failed")

        let respPayload: [String: Any] = ["model": "gpt-5", "input": "@frontier Refactor parser"]
        let fResp = TierClassifier.extractFrontierEscalation(path: "/v1/responses", payload: respPayload)
        expect(fResp.triggered && (fResp.strippedPayload["input"] as? String) == "Refactor parser",
               "@frontier responses extraction failed")

        // Modality and tool requirements come from protocol blocks, not prose or schema examples.
        let disabled = LocalWorkload([
            "tools": [["type": "function", "function": ["name": "image", "example": ["type": "image"]]]],
            "tool_choice": "none", "input": "Explain input_image and function_call."
        ])
        expect(!disabled.needsVision && !disabled.needsTools, "disabled tools and prose are not live calls or images")
        let screenshot = String(repeating: "A", count: 100_000)
        let nestedImage = LocalWorkload(["messages": [
            ["role": "user", "content": [["type": "tool_result", "content": [
                ["type": "image", "source": ["type": "base64", "data": screenshot]]
            ]]]]
        ]])
        expect(nestedImage.needsVision && nestedImage.needsTools && nestedImage.inputTokens < 100,
               "Anthropic tool screenshots require both capabilities, not 25K tokens of text")
        let responseImage = LocalWorkload(["input": [
            ["type": "function_call_output", "output": [["type": "input_image", "image_url": screenshot]]]
        ], "max_output_tokens": 4096])
        expect(responseImage.needsVision && responseImage.needsTools && responseImage.outputLimit == 4096,
               "Responses function outputs may carry images and a separate completion cap")
        let chatHistory = LocalWorkload(["messages": [["role": "assistant", "tool_calls": [["id": "one"]]]]])
        expect(chatHistory.needsTools && !chatHistory.needsVision, "tool history matters even without new definitions")
        let audio = LocalWorkload(["messages": [["role": "user", "content": [["type": "input_audio"]]]]])
        expect(audio.unsupportedMedia, "vision evidence must not be treated as audio support")

        // 4. PayloadNormalizer.forLocal strips cache_control and signed thinking blocks
        let cloudMsg: [String: Any] = [
            "model": "claude-sonnet-4-6",
            "system": [["type": "text", "text": "sys", "cache_control": ["type": "ephemeral"]]],
            "messages": [
                ["role": "assistant", "content": [
                    ["type": "thinking", "thinking": "secret", "signature": "sig123"],
                    ["type": "text", "text": "answer", "cache_control": ["type": "ephemeral"]]
                ]]
            ]
        ]
        let localSanitized = PayloadNormalizer.forLocal(cloudMsg, path: "/v1/messages")
        let localSys = (localSanitized["system"] as? [[String: Any]])?.first
        expect(localSys?["cache_control"] == nil, "cache_control not stripped from system")
        let localAsst = ((localSanitized["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        expect(localAsst?.count == 1 && (localAsst?.first?["type"] as? String) == "text" && localAsst?.first?["cache_control"] == nil,
               "signed thinking or cache_control not stripped for local")

        // 5. PayloadNormalizer.forCloud strips unsigned thinking blocks & local-only keys
        let localMsg: [String: Any] = [
            "model": "roster/code",
            "enable_thinking": false,
            "chat_template_kwargs": ["enable_thinking": false],
            "reasoning_budget_tokens": 0,
            "n_predict": 512,
            "messages": [
                ["role": "assistant", "content": [
                    ["type": "thinking", "thinking": "unsigned local thought"],
                    ["type": "text", "text": "local reply"]
                ]]
            ]
        ]
        let cloudSanitized = PayloadNormalizer.forCloud(localMsg, path: "/v1/messages", upstream: .anthropic, targetModel: "claude-sonnet-4-6")
        expect((cloudSanitized["model"] as? String) == "claude-sonnet-4-6", "target model not set")
        expect(cloudSanitized["enable_thinking"] == nil && cloudSanitized["chat_template_kwargs"] == nil &&
               cloudSanitized["reasoning_budget_tokens"] == nil && cloudSanitized["n_predict"] == nil,
               "local-only keys not stripped for cloud")
        let cloudAsst = ((cloudSanitized["messages"] as? [[String: Any]])?.first?["content"] as? [[String: Any]])
        expect(cloudAsst?.count == 1 && (cloudAsst?.first?["type"] as? String) == "text",
               "unsigned thinking block not stripped for Anthropic cloud")

        // 6. AutopilotLedger accounting, weekly rollover & atomic persistence
        let rawTmp = FileManager.default.temporaryDirectory.path
        let realTmp = realpath(rawTmp, nil).map { p -> String in defer { free(p) }; return String(cString: p) } ?? rawTmp
        let tmpDir = URL(fileURLWithPath: realTmp, isDirectory: true).appendingPathComponent("test-autopilot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let ledgerURL = tmpDir.appendingPathComponent("autopilot-ledger.json")
        var ledger = AutopilotLedger()
        ledger.localRequests = 8
        ledger.cloudRequests = 2
        ledger.localPromptTokens = 1_000_000
        ledger.localOutputTokens = 100_000
        ledger.cloudPromptTokens = 200_000
        ledger.cloudOutputTokens = 50_000
        ledger.loopsRescued = 2
        expect(ledger.localSharePercent == 81, "expected 81% local share, got \(ledger.localSharePercent ?? -1)")
        expect(ledger.estimatedSavedUSD == 4.5, "expected $4.50 saved, got \(ledger.estimatedSavedUSD)")
        try ledger.save(to: ledgerURL)
        let reloaded = AutopilotLedger.load(from: ledgerURL)
        expect(reloaded.localRequests == 8 && reloaded.loopsRescued == 2 && reloaded.localPromptTokens == 1_000_000,
               "ledger reload mismatch")
        var stale = ledger
        stale.periodStart = Date().addingTimeInterval(-8 * 86_400)
        stale.rollWeekIfNeeded()
        expect(stale.localRequests == 0 && stale.totalTokens == 0, "weekly rollover did not reset stale ledger")

        // 7. CacheBustTracker
        var tracker = CacheBustTracker()
        expect(tracker.observe(modelID: "m1", promptTokens: 4000, cachedTokens: 3600) == nil, "first turn should not bust")
        expect(tracker.observe(modelID: "m1", promptTokens: 4000, cachedTokens: 3200) == nil, "steady high hit should not bust")
        let bust = tracker.observe(modelID: "m1", promptTokens: 4000, cachedTokens: 160)
        expect(bust?.contains("4%") == true, "expected cache bust alert, got \(bust ?? "nil")")

        // 8. ModelRole.deep read/write/clear
        try ModelRole.write("hub-deep", for: .deep, controlRoot: tmpDir)
        expect(ModelRole.read(.deep, controlRoot: tmpDir) == "hub-deep", "deep role read failed")
        expect(ModelRole.allAssignments(controlRoot: tmpDir)["roster/deep"] == "hub-deep", "deep role missing from allAssignments")
        try ModelRole.write(nil, for: .deep, controlRoot: tmpDir)
        expect(ModelRole.read(.deep, controlRoot: tmpDir) == nil, "deep role clear failed")

        print("test_autopilot: OK")
    }
}
