import CryptoKit
import Foundation
import Security

enum RepairProvider: String, CaseIterable, Identifiable {
    case openRouter, claude, codex

    var id: Self { self }
    var title: String {
        switch self {
        case .openRouter: return "OpenRouter"
        case .claude: return "Claude (Anthropic API)"
        case .codex: return "Codex model (OpenAI API)"
        }
    }
}

private enum RepairFailure: LocalizedError {
    case signIn, code, key, preview, network, status(Int), reply

    var errorDescription: String? {
        switch self {
        case .signIn: return "Could not start OpenRouter sign-in. Please try again."
        case .code: return "Paste the authorization code shown by OpenRouter."
        case .key: return "An API key is missing or invalid."
        case .preview: return "The preview must contain text and fit within 16 KiB."
        case .network: return "Could not reach the provider securely. Check your connection and try again."
        case .status(401), .status(403): return "The provider denied access. Check the credential and model access."
        case .status(402): return "The provider requires available API credits."
        case .status(429): return "The provider’s rate or quota limit was reached."
        case .status(let code): return "The provider declined the request (HTTP \(code))."
        case .reply: return "The provider did not return a complete, supported reply."
        }
    }
}

private func validCredential(_ value: String) -> Bool {
    !value.isEmpty && value.utf8.count <= 4096 && value.utf8.allSatisfy { (33...126).contains($0) }
}

struct RepairSignIn {
    private let verifier: String
    let url: URL

    // OpenRouter's headless PKCE flow deliberately has no callback URL or local listener.
    // https://openrouter.ai/docs/guides/overview/auth/oauth#headless-apps-ssh-servers-containers
    init() throws {
        var random = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, 32, &random) == errSecSuccess else { throw RepairFailure.signIn }
        func base64URL(_ data: Data) -> String {
            data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        }
        verifier = base64URL(Data(random))
        let challenge = SHA256.hash(data: Data(verifier.utf8))
        var parts = URLComponents()
        parts.scheme = "https"; parts.host = "openrouter.ai"; parts.path = "/auth"
        parts.queryItems = [URLQueryItem(name: "code_challenge", value: base64URL(Data(challenge))),
                            URLQueryItem(name: "code_challenge_method", value: "S256"),
                            URLQueryItem(name: "key_label", value: "Local Models troubleshooting"),
                            URLQueryItem(name: "expiration", value: "1-hour")]
        guard let url = parts.url else { throw RepairFailure.signIn }
        self.url = url
    }

    func exchangeRequest(code: String) throws -> URLRequest {
        guard validCredential(code) else { throw RepairFailure.code }
        return try RepairEndpoint.exchange.post(["code": code, "code_verifier": verifier, "code_challenge_method": "S256"])
    }

    func exchange(code: String) async throws -> String {
        let json = try await RepairHTTP.send(exchangeRequest(code: code))
        guard let key = json["key"] as? String, validCredential(key) else { throw RepairFailure.reply }
        return key
    }
}

enum RepairCloud {
    // The preview is the *entire* prompt. No chat/session state, instructions, files,
    // system metadata, or tool definitions are appended by this client.
    static func request(provider: RepairProvider, key: String, preview: String) throws -> URLRequest {
        guard validCredential(key) else { throw RepairFailure.key }
        guard preview.utf8.count <= 16 * 1024, preview.contains(where: { !$0.isWhitespace }) else { throw RepairFailure.preview }
        var request: URLRequest
        switch provider {
        case .openRouter:
            request = try RepairEndpoint.openRouter.post([
                "model": "anthropic/claude-haiku-5.5", "messages": [["role": "user", "content": preview]],
                "max_tokens": 2048, "provider": ["only": ["anthropic"], "allow_fallbacks": false],
                "plugins": [["id": "web", "enabled": false]]
            ])
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        case .claude:
            request = try RepairEndpoint.claude.post([
                "model": "claude-haiku-5-5", "messages": [["role": "user", "content": preview]], "max_tokens": 2048
            ])
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        case .codex:
            // A current Codex model, not the Codex agent: https://developers.openai.com/codex/models
            request = try RepairEndpoint.codex.post([
                "model": "gpt-6.2-sol", "input": preview, "max_output_tokens": 2048,
                "reasoning": ["effort": "low"], "store": false
            ])
            request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    static func advise(provider: RepairProvider, key: String, preview: String) async throws -> String {
        let json = try await RepairHTTP.send(request(provider: provider, key: key, preview: preview))
        return try advice(provider: provider, json: json)
    }

    static func advice(provider: RepairProvider, json: [String: Any]) throws -> String {
        let text: String?
        switch provider {
        case .openRouter:
            guard let choices = json["choices"] as? [[String: Any]], choices.count == 1,
                  choices[0]["finish_reason"] as? String == "stop", let message = choices[0]["message"] as? [String: Any],
                  message["role"] as? String == "assistant",
                  message["tool_calls"] == nil || message["tool_calls"] is NSNull || (message["tool_calls"] as? [Any])?.isEmpty == true,
                  message["function_call"] == nil || message["function_call"] is NSNull else { throw RepairFailure.reply }
            text = message["content"] as? String
        case .claude:
            guard json["role"] as? String == "assistant", json["stop_reason"] as? String == "end_turn",
                  let blocks = json["content"] as? [[String: Any]] else { throw RepairFailure.reply }
            // Thinking/signature blocks are not advice. Reject all other non-text blocks (including tool use).
            text = try singleText(blocks, textType: "text", ignored: ["thinking", "redacted_thinking"])
        case .codex:
            guard json["status"] as? String == "completed", let items = json["output"] as? [[String: Any]] else { throw RepairFailure.reply }
            var final: String?
            for item in items {
                if item["type"] as? String == "reasoning" { continue }
                guard item["type"] as? String == "message", item["role"] as? String == "assistant" else { throw RepairFailure.reply }
                if item["phase"] as? String == "commentary" { continue }
                guard final == nil, let blocks = item["content"] as? [[String: Any]] else { throw RepairFailure.reply }
                final = try singleText(blocks, textType: "output_text", ignored: [])
            }
            text = final
        }
        guard let text, text.utf8.count <= 32 * 1024, text.contains(where: { !$0.isWhitespace }),
              !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else { throw RepairFailure.reply }
        return text
    }

    private static func singleText(_ blocks: [[String: Any]], textType: String, ignored: Set<String>) throws -> String {
        var text: String?
        for block in blocks {
            guard let kind = block["type"] as? String else { throw RepairFailure.reply }
            if ignored.contains(kind) { continue }
            guard kind == textType, text == nil, let value = block["text"] as? String else { throw RepairFailure.reply }
            text = value
        }
        guard let text else { throw RepairFailure.reply }
        return text
    }
}

private enum RepairEndpoint: String {
    case exchange = "https://openrouter.ai/api/v1/auth/keys"
    case openRouter = "https://openrouter.ai/api/v1/chat/completions"
    case claude = "https://api.anthropic.com/v1/messages"
    case codex = "https://api.openai.com/v1/responses"

    func post(_ body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: URL(string: rawValue)!, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 45)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        request.setValue("Local-Models", forHTTPHeaderField: "User-Agent")
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { throw RepairFailure.reply }
        request.httpBody = data
        return request
    }
}

private final class RepairHTTP: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // Never forward a credential, verifier, or preview, even to a same-host redirect.
    }

    static func send(_ request: URLRequest) async throws -> [String: Any] {
        try Task.checkCancellation()
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil; config.urlCredentialStorage = nil; config.httpCookieStorage = nil
        config.httpShouldSetCookies = false; config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 45; config.timeoutIntervalForResource = 60
        let session = URLSession(configuration: config, delegate: RepairHTTP(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        do {
            return try await withTaskCancellationHandler {
                let (bytes, response) = try await session.bytes(for: request)
                guard let http = response as? HTTPURLResponse, http.url == request.url else { throw RepairFailure.reply }
                guard (200..<300).contains(http.statusCode) else { throw RepairFailure.status(http.statusCode) }
                let maxBytes = 128 * 1024
                guard http.expectedContentLength <= Int64(maxBytes) else { throw RepairFailure.reply }
                var data = Data()
                if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
                for try await byte in bytes {
                    guard data.count < maxBytes else { throw RepairFailure.reply }
                    data.append(byte)
                }
                try Task.checkCancellation()
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw RepairFailure.reply }
                return json
            } onCancel: { session.invalidateAndCancel() }
        } catch {
            try Task.checkCancellation()
            if let failure = error as? RepairFailure { throw failure }
            // Neither a URL loading error nor a provider's error document is safe to display verbatim.
            if (error as? URLError) != nil { throw RepairFailure.network }
            throw RepairFailure.reply
        }
    }
}
