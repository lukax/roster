import Foundation
import MLXLMCommon
import Tokenizers

// Offline TokenizerLoader bridging swift-transformers into mlx-swift-lm 3.x
// without pulling in swift-huggingface or macro plugins. Falls back to pure-Swift
// TiktokenBridge for checkpoints (such as Qwen4-35B-A3B-oQ4e-mtp) that ship
// tiktoken.model instead of tokenizer.json.
struct LocalTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        let fm = FileManager.default
        let tokenizerJSON = directory.appendingPathComponent("tokenizer.json")
        let tiktokenModel = directory.appendingPathComponent("tiktoken.model")
        if fm.fileExists(atPath: tokenizerJSON.path) || !fm.fileExists(atPath: tiktokenModel.path) {
            let upstream = try await Tokenizers.AutoTokenizer.from(modelFolder: directory)
            return TokenizerBridge(upstream)
        }
        return try TiktokenBridge(directory: directory)
    }
}

private struct TokenizerBridge: MLXLMCommon.Tokenizer {
    private let upstream: any Tokenizers.Tokenizer

    init(_ upstream: any Tokenizers.Tokenizer) {
        self.upstream = upstream
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }

    func convertTokenToId(_ token: String) -> Int? {
        upstream.convertTokenToId(token)
    }

    func convertIdToToken(_ id: Int) -> String? {
        upstream.convertIdToToken(id)
    }

    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(
                messages: messages, tools: tools, additionalContext: additionalContext
            )
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}

// MARK: - Pure-Swift Offline Tiktoken Tokenizer (Qwen4 / cl100k-style BPE)

private final class TiktokenBridge: MLXLMCommon.Tokenizer, @unchecked Sendable {
    private let encoder: [Data: Int]
    private let decoder: [Int: Data]
    private let specialEncoder: [String: Int]
    private let specialDecoder: [Int: String]
    private let specialRegex: NSRegularExpression?
    private let pretokenizeRegex: NSRegularExpression
    private let lock = NSLock()
    private var bpeCache: [Data: [Int]] = [:]

    let bosToken: String?
    let eosToken: String?
    let unknownToken: String?

    init(directory: URL) throws {
        let modelURL = directory.appendingPathComponent("tiktoken.model")
        let raw = try String(contentsOf: modelURL, encoding: .utf8)
        var enc: [Data: Int] = [:]
        var dec: [Int: Data] = [:]
        enc.reserveCapacity(160_000)
        dec.reserveCapacity(160_000)
        for line in raw.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2,
                  let data = Data(base64Encoded: String(parts[0])),
                  let rank = Int(parts[1]) else { continue }
            enc[data] = rank
            dec[rank] = data
        }

        var specEnc: [String: Int] = [:]
        var specDec: [Int: String] = [:]
        var bos: String? = nil
        var eos: String? = "<|im_end|>"
        var unk: String? = nil
        var pattern = #"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+"#

        let cfgURL = directory.appendingPathComponent("tokenizer_config.json")
        if let cfgData = try? Data(contentsOf: cfgURL),
           let obj = try? JSONSerialization.jsonObject(with: cfgData) as? [String: Any] {
            if let b = obj["bos_token"] as? String { bos = b }
            if let e = obj["eos_token"] as? String { eos = e }
            if let u = obj["unk_token"] as? String { unk = u }
            if let pat = obj["pretokenize_regex"] as? String, !pat.isEmpty {
                if (try? NSRegularExpression(pattern: pat)) != nil {
                    pattern = pat
                }
            }
            if let added = obj["added_tokens_decoder"] as? [String: Any] {
                for (idStr, val) in added {
                    guard let id = Int(idStr),
                          let dict = val as? [String: Any],
                          let content = dict["content"] as? String else { continue }
                    specEnc[content] = id
                    specDec[id] = content
                }
            }
        }

        self.encoder = enc
        self.decoder = dec
        self.specialEncoder = specEnc
        self.specialDecoder = specDec
        self.bosToken = bos
        self.eosToken = eos
        self.unknownToken = unk
        self.pretokenizeRegex = try NSRegularExpression(pattern: pattern)

        if !specEnc.isEmpty {
            let escaped = specEnc.keys
                .sorted { $0.count > $1.count }
                .map { NSRegularExpression.escapedPattern(for: $0) }
                .joined(separator: "|")
            self.specialRegex = try? NSRegularExpression(pattern: escaped)
        } else {
            self.specialRegex = nil
        }
    }

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        guard !text.isEmpty else { return [] }
        var result: [Int] = []
        if let specialRegex {
            let ns = text as NSString
            let fullRange = NSRange(location: 0, length: ns.length)
            var last = 0
            for match in specialRegex.matches(in: text, range: fullRange) {
                if match.range.location > last {
                    let sub = ns.substring(with: NSRange(location: last, length: match.range.location - last))
                    encodeOrdinary(sub, into: &result)
                }
                let tokStr = ns.substring(with: match.range)
                if let id = specialEncoder[tokStr] {
                    result.append(id)
                } else {
                    encodeOrdinary(tokStr, into: &result)
                }
                last = match.range.location + match.range.length
            }
            if last < ns.length {
                encodeOrdinary(ns.substring(from: last), into: &result)
            }
        } else {
            encodeOrdinary(text, into: &result)
        }
        return result
    }

    private func encodeOrdinary(_ text: String, into out: inout [Int]) {
        let ns = text as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        for match in pretokenizeRegex.matches(in: text, range: fullRange) {
            let piece = ns.substring(with: match.range)
            let pieceData = Data(piece.utf8)
            if let direct = encoder[pieceData] {
                out.append(direct)
                continue
            }
            lock.lock()
            let cached = bpeCache[pieceData]
            lock.unlock()
            if let cached {
                out.append(contentsOf: cached)
                continue
            }
            let merged = bytePairEncode(pieceData)
            lock.lock()
            if bpeCache.count < 32_768 {
                bpeCache[pieceData] = merged
            }
            lock.unlock()
            out.append(contentsOf: merged)
        }
    }

    private func bytePairEncode(_ piece: Data) -> [Int] {
        if piece.count <= 1 {
            return encoder[piece].map { [$0] } ?? []
        }
        var parts = piece.map { Data([$0]) }
        while parts.count > 1 {
            var bestRank = Int.max
            var bestIdx = -1
            for i in 0 ..< (parts.count - 1) {
                var merged = Data(capacity: parts[i].count + parts[i + 1].count)
                merged.append(parts[i])
                merged.append(parts[i + 1])
                if let rank = encoder[merged], rank < bestRank {
                    bestRank = rank
                    bestIdx = i
                }
            }
            if bestIdx < 0 { break }
            var combined = Data(capacity: parts[bestIdx].count + parts[bestIdx + 1].count)
            combined.append(parts[bestIdx])
            combined.append(parts[bestIdx + 1])
            parts[bestIdx] = combined
            parts.remove(at: bestIdx + 1)
        }
        return parts.compactMap { encoder[$0] }
    }

    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        var bytes = Data()
        bytes.reserveCapacity(tokenIds.count * 4)
        for id in tokenIds {
            if let spec = specialDecoder[id] {
                if !skipSpecialTokens {
                    bytes.append(contentsOf: spec.utf8)
                }
            } else if let d = decoder[id] {
                bytes.append(d)
            }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    func convertTokenToId(_ token: String) -> Int? {
        if let id = specialEncoder[token] { return id }
        return encoder[Data(token.utf8)]
    }

    func convertIdToToken(_ id: Int) -> String? {
        if let spec = specialDecoder[id] { return spec }
        if let d = decoder[id] { return String(decoding: d, as: UTF8.self) }
        return nil
    }

    func applyChatTemplate(
        messages: [[String: any Sendable]],
        tools: [[String: any Sendable]]?,
        additionalContext: [String: any Sendable]?
    ) throws -> [Int] {
        let enableThinking = (additionalContext?["enable_thinking"] as? Bool) ?? true
        var prompt = ""

        var hasSystem = false
        var startIdx = 0
        if let first = messages.first, (first["role"] as? String) == "system" {
            hasSystem = true
            startIdx = 1
            prompt += "<|im_start|>system\n"
            prompt += (first["content"] as? String) ?? ""
            if let tools, !tools.isEmpty {
                prompt += "\n\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\nYou are provided with function signatures within <tools></tools> XML tags:\n<tools>\n"
                for tool in tools {
                    if let data = try? JSONSerialization.data(withJSONObject: tool),
                       let s = String(data: data, encoding: .utf8) {
                        prompt += s + "\n"
                    }
                }
                prompt += "</tools>\n\nFor each function call, return a json object with function name and arguments within <tool_call></tool_call> XML tags:\n<tool_call>\n{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call>"
            }
            prompt += "<|im_end|>\n"
        } else if let tools, !tools.isEmpty {
            prompt += "<|im_start|>system\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\nYou are provided with function signatures within <tools></tools> XML tags:\n<tools>\n"
            for tool in tools {
                if let data = try? JSONSerialization.data(withJSONObject: tool),
                   let s = String(data: data, encoding: .utf8) {
                    prompt += s + "\n"
                }
            }
            prompt += "</tools>\n\nFor each function call, return a json object with function name and arguments within <tool_call></tool_call> XML tags:\n<tool_call>\n{\"name\": <function-name>, \"arguments\": <args-json-object>}\n</tool_call><|im_end|>\n"
        }
        _ = hasSystem

        for i in startIdx ..< messages.count {
            let msg = messages[i]
            let role = (msg["role"] as? String) ?? "user"
            let content = (msg["content"] as? String) ?? ""
            if role == "tool" {
                prompt += "<|im_start|>user\n<tool_response>\n\(content)\n</tool_response><|im_end|>\n"
            } else {
                prompt += "<|im_start|>\(role)\n\(content)<|im_end|>\n"
            }
        }
        prompt += "<|im_start|>assistant\n"
        if !enableThinking {
            prompt += "<think>\n\n</think>\n\n"
        }
        return encode(text: prompt, addSpecialTokens: true)
    }
}
