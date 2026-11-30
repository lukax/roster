import CryptoKit
import Foundation

// Compile with HostedRepair.swift as a standalone executable. Never opens a socket.
@main struct HostedRepairContract {
    private static func object(_ request: URLRequest) throws -> [String: Any] {
        precondition(request.httpMethod == "POST" && !request.httpShouldHandleCookies)
        precondition(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        return try JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
    }

    private static func rejected(_ perform: () throws -> Void) {
        do { try perform(); fatalError("Unsafe input or non-text output was accepted") }
        catch { precondition(!error.localizedDescription.contains("fixture-secret")) }
    }

    static func main() throws {
        let signIn = try RepairSignIn()
        let anotherSignIn = try RepairSignIn()
        precondition(signIn.url != anotherSignIn.url)
        let parts = URLComponents(url: signIn.url, resolvingAgainstBaseURL: false)!
        let fields = Dictionary(uniqueKeysWithValues: parts.queryItems!.map { ($0.name, $0.value!) })
        precondition(parts.scheme == "https" && parts.host == "openrouter.ai" && parts.path == "/auth")
        precondition(fields["callback_url"] == nil && fields["code_verifier"] == nil && fields["code_challenge_method"] == "S256")
        let exchange = try signIn.exchangeRequest(code: "fixture-code")
        precondition(exchange.url!.absoluteString == "https://openrouter.ai/api/v1/auth/keys")
        let auth = try object(exchange)
        precondition(Set(auth.keys) == ["code", "code_verifier", "code_challenge_method"])
        precondition(auth["code"] as? String == "fixture-code" && auth["code_challenge_method"] as? String == "S256")
        let verifier = auth["code_verifier"] as! String
        let hash = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
        precondition(verifier.utf8.count == 43 && fields["code_challenge"] == hash)
        rejected { _ = try signIn.exchangeRequest(code: "") }

        let preview = " Reviewed preview\n\"quoted\" café <only this text> "
        let key = "fixture-secret", answer = "**Literal** <do not render>\nNo action taken."
        for provider in RepairProvider.allCases {
            rejected { _ = try RepairCloud.request(provider: provider, key: "fixture-secret\r\nInjected: yes", preview: preview) }
            rejected { _ = try RepairCloud.request(provider: provider, key: key, preview: " \n") }
            rejected { _ = try RepairCloud.request(provider: provider, key: key, preview: String(repeating: "é", count: 8193)) }
            let request = try RepairCloud.request(provider: provider, key: key, preview: preview)
            precondition(!String(decoding: request.httpBody!, as: UTF8.self).contains(key))
            let body = try object(request)
            let success: [String: Any], tool: [String: Any]
            switch provider {
            case .openRouter:
                precondition(request.url!.absoluteString == "https://openrouter.ai/api/v1/chat/completions")
                precondition(body["model"] as? String == "anthropic/claude-haiku-5.5")
                precondition(Set(body.keys) == ["model", "messages", "max_tokens", "plugins", "provider"])
                let routing = body["provider"] as! [String: Any], plugins = body["plugins"] as! [[String: Any]]
                precondition(routing["only"] as? [String] == ["anthropic"] && routing["allow_fallbacks"] as? Bool == false)
                precondition(plugins.count == 1 && plugins[0]["id"] as? String == "web" && plugins[0]["enabled"] as? Bool == false)
                success = ["choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": answer]]]]
                tool = ["choices": [["finish_reason": "stop", "message": ["role": "assistant", "content": answer, "tool_calls": [["type": "function"]]]]]]
            case .claude:
                precondition(request.url!.absoluteString == "https://api.anthropic.com/v1/messages")
                precondition(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
                precondition(body["model"] as? String == "claude-haiku-5-5" && Set(body.keys) == ["messages", "model", "max_tokens"])
                success = ["role": "assistant", "stop_reason": "end_turn", "content": [["type": "thinking"], ["type": "text", "text": answer]]]
                tool = ["role": "assistant", "stop_reason": "end_turn", "content": [["type": "tool_use"], ["type": "text", "text": answer]]]
            case .codex:
                precondition(request.url!.absoluteString == "https://api.openai.com/v1/responses")
                precondition(Set(body.keys) == ["model", "input", "max_output_tokens", "reasoning", "store"])
                precondition(body["model"] as? String == "gpt-6.2-sol" && body["store"] as? Bool == false && body["input"] as? String == preview)
                let reply: [String: Any] = ["type": "message", "role": "assistant", "content": [["type": "output_text", "text": answer]]]
                success = ["status": "completed", "output": [["type": "reasoning"], reply]]
                tool = ["status": "completed", "output": [reply, ["type": "function_call"]]]
            }
            if provider != .codex {
                precondition(body["messages"] as? [[String: String]] == [["role": "user", "content": preview]])
            }
            precondition(request.value(forHTTPHeaderField: "Authorization") == (provider == .claude ? nil : "Bearer " + key))
            precondition(request.value(forHTTPHeaderField: "x-api-key") == (provider == .claude ? key : nil))
            let result = try RepairCloud.advice(provider: provider, json: success)
            precondition(result == answer)
            rejected { _ = try RepairCloud.advice(provider: provider, json: tool) }
            rejected { _ = try RepairCloud.advice(provider: provider, json: ["error": ["message": key]]) }
        }
        print("Hosted repair: PKCE, fixed destinations, preview-only requests, and text-only replies passed.")
    }
}
