import Foundation

enum ClientSnippet: String, CaseIterable, Identifiable {
    case omp = "omp"
    case openCode = "OpenCode"
    case claudeCode = "Claude Code"
    case codex = "Codex"
    case env = "Env"
    case curl = "curl"

    var id: String { rawValue }

    private func json(_ value: String) -> String {
        // JSON strings are also valid double-quoted YAML scalars.
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: try! encoder.encode(value), as: UTF8.self)
    }

    private func shell(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func limits(_ tokens: Int) -> (context: Int, output: Int) {
        let context = tokens >= 16_384 ? Int(Double(tokens) * 0.9) : tokens
        return (context, min(32_768, max(1, context / 2)))
    }

    static func openCodeModel(name: String, context: Int, capabilities: ModelCapabilities) -> [String: Any] {
        let limits = limits(context)
        var model: [String: Any] = ["name": name, "limit": ["context": limits.context, "output": limits.output]]
        if capabilities.vision == true {
            model["attachment"] = true
            model["modalities"] = ["input": ["text", "image"], "output": ["text"]]
        }
        model["tool_call"] = capabilities.tools
        return model
    }

    static func openCodeProvider(baseURL: String, models: [String: [String: Any]]) -> [String: Any] {
        ["npm": "@ai-sdk/openai-compatible", "options": ["baseURL": baseURL, "apiKey": "roster-local"], "models": models]
    }

    func render(modelID: String, baseURL: String, contextTokens: Int, capabilities: ModelCapabilities = .init()) -> String {
        switch self {
        case .omp:
            let (safeContext, maxTokens) = Self.limits(contextTokens)
            let input = capabilities.vision == true ? "[text, image]" : "[text]"
            // Copied configs intentionally request short non-thinking replies.
            let thinking = capabilities.thinking == true ? """

                    compat:
                      extraBody:
                        enable_thinking: false
                        chat_template_kwargs: { enable_thinking: false }
            """ : ""
            return """
            # ~/.omp/agent/models.yml
            providers:
              roster:
                type: llama.cpp
                baseUrl: \(json(baseURL))
                apiKey: roster-local
                api: openai-completions
                models:
                  - id: \(json(modelID))
                    input: \(input)
                    reasoning: false\(thinking)
                    contextWindow: \(safeContext)
                    maxTokens: \(maxTokens)
            # Recommended: omp config set compaction.summaryMaxTokens \(safeContext * 2 / 5)
            """
        case .openCode:
            let model = Self.openCodeModel(name: modelID, context: contextTokens, capabilities: capabilities)
            let provider = Self.openCodeProvider(baseURL: baseURL, models: [modelID: model])
            let data = try! JSONSerialization.data(withJSONObject: ["provider": ["roster": provider]],
                                                   options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            return String(decoding: data, as: UTF8.self)
        case .claudeCode:
            let rootURL = baseURL.hasSuffix("/v1") ? String(baseURL.dropLast(3)) : baseURL
            return """
            ANTHROPIC_BASE_URL=\(shell(rootURL)) \\
            ANTHROPIC_AUTH_TOKEN="roster-local" \\
            ANTHROPIC_API_KEY="roster-local" \\
            claude --model \(shell(modelID))
            """
        case .codex:
            return """
            OPENAI_BASE_URL=\(shell(baseURL)) \\
            OPENAI_API_KEY="roster-local" \\
            codex -m \(shell(modelID))
            """
        case .env:
            return """
            export OPENAI_BASE_URL=\(shell(baseURL))
            export OPENAI_API_KEY="roster-local"
            export OPENAI_MODEL=\(shell(modelID))
            """
        case .curl:
            let body = #"{"model":\#(json(modelID)),"messages":[{"role":"user","content":"Hello"}]}"#
            return """
            curl -sS \(shell(baseURL + "/chat/completions")) \\
              -H "Content-Type: application/json" \\
              -d \(shell(body))
            """
        }
    }
}
