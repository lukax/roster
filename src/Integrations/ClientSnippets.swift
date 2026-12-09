import Foundation

enum ClientSnippet: String, CaseIterable, Identifiable {
    case omp = "omp"
    case openCode = "OpenCode"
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

    func render(modelID: String, baseURL: String, contextTokens: Int) -> String {
        let safeContext = contextTokens >= 16_384 ? Int(Double(contextTokens) * 0.9) : contextTokens
        let maxTokens = min(32_768, max(1, safeContext / 2))
        switch self {
        case .omp:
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
                    reasoning: false
                    compat:
                      extraBody:
                        enable_thinking: false
                        chat_template_kwargs: { enable_thinking: false }
                    contextWindow: \(safeContext)
                    maxTokens: \(maxTokens)
            # Recommended: omp config set compaction.summaryMaxTokens \(safeContext * 2 / 5)
            """
        case .openCode:
            return """
            {
              "provider": {
                "roster": {
                  "npm": "@ai-sdk/openai-compatible",
                  "options": { "baseURL": \(json(baseURL)), "apiKey": "roster-local" },
                  "models": {
                    \(json(modelID)): { "name": \(json(modelID)), "limit": { "context": \(safeContext), "output": \(maxTokens) } }
                  }
                }
              }
            }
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
