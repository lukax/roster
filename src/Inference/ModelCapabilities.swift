import Foundation

/// Properties of a particular worker, never permissions or a model-name heuristic.
/// nil means unknown: older workers don't report all template capabilities.
struct ModelCapabilities: Equatable, Sendable {
    var vision: Bool?
    var tools: Bool?
    var thinking: Bool?
    var webUI: Bool?
    var slots: Int?
    var contextTokens: Int?
    var reasoningBudget: ReasoningBudget?

    // `capabilities` in /v1/models can be replaced by the user's advertising
    // preferences. Only /props describes the actual loaded worker and template.
    static func reported(by data: Data) -> Self {
        struct Properties: Decodable {
            struct Modalities: Decodable { let vision: Bool? }
            struct Template: Decodable {
                let supports_tools, supports_tool_calls, supports_thinking: Bool?
            }
            let modalities: Modalities?
            let chat_template_caps: Template?
            let chat_template: String?
            let ui: Bool?
            let total_slots: Int?
        }
        guard let props = try? JSONDecoder().decode(Properties.self, from: data) else { return Self() }
        let caps = props.chat_template_caps
        var result = Self(vision: props.modalities?.vision, thinking: caps?.supports_thinking, webUI: props.ui,
                          slots: props.total_slots.flatMap { $0 > 0 ? $0 : nil })
        // A complete tool round needs both definitions and assistant calls in history.
        if caps?.supports_tools == false || caps?.supports_tool_calls == false { result.tools = false }
        else if caps?.supports_tools == true && caps?.supports_tool_calls == true { result.tools = true }
        // llama.cpp exposes the template but not its enable_thinking switch as a flag.
        // Supporting reasoning_effort alone doesn't establish this switch.
        if result.thinking == nil, let template = props.chat_template {
            result.thinking = usesThinkingSwitch(template)
        }
        return result
    }

    // Match the direct omp provider: ignore prose, comments and quoted strings.
    private static let tags = try! NSRegularExpression(pattern: #"(?s)\{#.*?#\}|\{%.*?%\}|\{\{.*?\}\}"#)
    private static func usesThinkingSwitch(_ template: String) -> Bool {
        guard template.contains("enable_thinking") else { return false }
        var found = false
        tags.enumerateMatches(in: template, range: NSRange(template.startIndex..., in: template)) { match, _, stop in
            guard let match, let range = Range(match.range, in: template) else { return }
            let tag = template[range]
            guard !tag.hasPrefix("{#"), tag.contains("enable_thinking") else { return }
            let code = tag.replacingOccurrences(of: #""(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'"#, with: "", options: .regularExpression)
            if code.range(of: #"\benable_thinking\b"#, options: .regularExpression) != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    static func launch(vision: Bool, mlx: Bool, splash: Bool) -> Self {
        // The current MLX transport accepts text only, even for VLM directories.
        // Splash verifies the same tool and thinking template for every admitted package.
        Self(vision: !mlx && vision, tools: splash ? true : nil, thinking: splash ? true : mlx ? false : nil,
             webUI: !mlx && !splash, slots: mlx ? 1 : nil)
    }

    func resolvingUnknowns(from fallback: Self) -> Self {
        Self(vision: vision ?? fallback.vision, tools: tools ?? fallback.tools, thinking: thinking ?? fallback.thinking,
             webUI: webUI ?? fallback.webUI, slots: slots ?? fallback.slots,
             contextTokens: contextTokens ?? fallback.contextTokens, reasoningBudget: reasoningBudget ?? fallback.reasoningBudget)
    }

    var discovery: [String: Bool] {
        var result = ["vision": vision == true]
        result["tools"] = tools
        result["thinking"] = thinking
        return result
    }
}
