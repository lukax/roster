import Foundation

struct SplashPrompt { let tokens: [Int32]; let startsThinking: Bool }
struct SplashSampling {
    var temperature: Float = 0
    var topP: Float = 1
    var topK: Int = 0
    var presencePenalty: Float = 0
    var frequencyPenalty: Float = 0
    var repetitionPenalty: Float = 1
    var minP: Float = 0
    var seed = UInt64.random(in: .min ... .max)
}
/// A reply that starts inside the template's reasoning block. The engine closes the block itself
/// after `budget` tokens, and until it closes selects no stop token: this model otherwise ends some
/// replies inside their reasoning, with no answer and no tool call. Where a call may follow, a call's
/// opening closes the block too.
struct SplashThinking { let budget: Int; let mayCallTools: Bool }
struct SplashMetrics {
    let promptTokens, cachedTokens, generatedTokens, firstBatchTokens: Int
    let promptMS, decodeMS, wallMS: Double
    let draftedTokens, acceptedDraftTokens, draftCycles, deduplicatedTokens: Int
    let finishReason: String
}

private final class SplashTokenizer {
    let handle: OpaquePointer
    let count: Int
    private(set) var channels = [Int32: String]()
    private(set) var endThink: Int32 = -1, toolCall: Int32 = -1
    // The GGUF's published sampling, else llama.cpp's own defaults: the same values
    // the llama.cpp backend applies to this file when Roster passes no sampler flags.
    let samplingDefaults: SplashSampling
    init(_ target: URL) throws {
        guard let handle = splash_vocab_open(target.path) else {
            throw SplashEngineError.invalid("Could not load the supported GGUF vocabulary and Jinja template.")
        }
        self.handle = handle
        count = Int(splash_vocab_count(handle))
        for name in ["<think>", "</think>", "<tool_call>", "</tool_call>"] {
            let id = splash_single_special(handle, name)
            guard id >= 0, channels.updateValue(name, forKey: id) == nil else {
                throw SplashEngineError.invalid("Missing or ambiguous channel token in the GGUF vocabulary.")
            }
            if name == "</think>" { endThink = id } else if name == "<tool_call>" { toolCall = id }
        }
        func meta(_ key: String) -> Double? {
            var value = 0.0
            return splash_meta_number(handle, key, &value) ? value : nil
        }
        var s = SplashSampling()
        let temp = meta("general.sampling.temp").map(Float.init) ?? 0.8
        s.temperature = temp == 0 || (temp >= Float.leastNormalMagnitude && temp <= 2) ? temp : 0.8
        let topK = meta("general.sampling.top_k").flatMap { Int(exactly: $0) } ?? 40
        s.topK = (0...Int(Int32.max)).contains(topK) ? topK : 40
        let topP = meta("general.sampling.top_p").map(Float.init) ?? 0.95
        s.topP = topP > 0 && topP <= 1 ? topP : 0.95
        let minP = meta("general.sampling.min_p").map(Float.init) ?? 0.05
        s.minP = (0...1).contains(minP) ? minP : 0.05
        let repeatPenalty = meta("general.sampling.penalty_repeat").map(Float.init) ?? 1
        s.repetitionPenalty = repeatPenalty > 0 && repeatPenalty <= 2 ? repeatPenalty : 1
        samplingDefaults = s
    }
    deinit { splash_vocab_close(handle) }
    func result(_ pointer: OpaquePointer?) throws -> SplashPrompt {
        guard let pointer else { throw SplashEngineError.invalid("The model could not tokenize this prompt.") }
        defer { splash_tokens_free(pointer) }
        let ids = UnsafeBufferPointer(start: splash_tokens_data(pointer), count: splash_tokens_count(pointer))
        return SplashPrompt(tokens: Array(ids), startsThinking: splash_tokens_thinking(pointer))
    }
}

private extension Data {
    mutating func integer<T: FixedWidthInteger>(_ value: T) {
        var n = value.littleEndian
        Swift.withUnsafeBytes(of: &n) { append(contentsOf: $0) }
    }
    func field<T: FixedWidthInteger>(_ type: T.Type, _ offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
    func u32(_ i: Int) -> Int { Int(field(UInt32.self, i)) }
    func u64(_ i: Int) -> UInt64 { field(UInt64.self, i) }
}

/// SPLH v17 plus Roster's v18 live elapsed-microseconds field on TOKENS only.
/// The wire count, not emitted Strings or callback count, measures the decode.
private enum Wire {
    static let version: UInt16 = 18
    static let magic: UInt32 = 0x484c5053 // SPLH
    static func header(_ kind: UInt16, _ size: Int) -> Data {
        var data = Data(capacity: size + 16)
        data.integer(magic); data.integer(version); data.integer(kind); data.integer(UInt64(size))
        return data
    }
    static func receive(_ child: SplashChild, until: Double, tick: () throws -> Void = {}) throws -> (UInt16, Data) {
        let h = try child.read(count: 16, until: until, tick: tick)
        guard h.field(UInt32.self, 0) == magic, h.field(UInt16.self, 4) == version else {
            throw SplashEngineError.transport("Incompatible bundled Splash protocol (requires SPLH v18).")
        }
        let kind = h.field(UInt16.self, 6), size = h.u64(8)
        let limit: ClosedRange<UInt64>
        switch kind {
        case 0x100: limit = 25...(21 + 4 * 1024) // READY and bounded stop token list
        case 0x101: limit = 27...27              // START
        case 0x102: limit = 28...(24 + 4 * 4096) // TOKENS, native max batch 4096
        case 0x104: limit = 62...62              // DONE, generation has no option logits
        case 0x105: limit = 27...(27 + 2 * 1024 * 1024) // ERROR
        case 0x108: limit = 20...20              // PROMPT_PROGRESS
        case 0x109: limit = 26...(26 + 1024 * 1024) // START_FAILED
        case 0x10a: limit = 8...8                // WARMING
        default: throw SplashEngineError.frame
        }
        guard limit.contains(size) else { throw SplashEngineError.frame }
        return (kind, try child.read(count: Int(size), until: until, tick: tick))
    }
}

/// Byte-level BPE tokens may split one scalar across native token batches. Flush
/// every complete scalar immediately; keep only an incomplete UTF-8 suffix.
private struct PieceDecoder {
    var bytes = [UInt8]()
    var scratch = [CChar](repeating: 0, count: 256)

    mutating func append(_ token: Int32, using vocab: OpaquePointer) throws {
        var size = splash_token_piece(vocab, token, &scratch, Int32(scratch.count))
        if size < 0 {
            guard size >= -65536 else { throw SplashEngineError.frame }
            scratch = [CChar](repeating: 0, count: Int(-size))
            size = splash_token_piece(vocab, token, &scratch, Int32(scratch.count))
        }
        guard size >= 0, size <= scratch.count else { throw SplashEngineError.frame }
        scratch.withUnsafeBytes { bytes.append(contentsOf: $0.prefix(Int(size))) }
    }
    mutating func emit(final: Bool = false, _ callback: (String) throws -> Void) throws {
        guard !bytes.isEmpty else { return }
        var end = bytes.count
        if !final {
            var start = end - 1
            while start > 0 && end - start < 4 && bytes[start] & 0xc0 == 0x80 { start -= 1 }
            let expected: Int
            switch bytes[start] {
            case 0xc2...0xdf: expected = 2
            case 0xe0...0xef: expected = 3
            case 0xf0...0xf4: expected = 4
            default: expected = 1
            }
            if end - start < expected { end = start }
        }
        if end > 0 {
            try callback(String(decoding: bytes[..<end], as: UTF8.self))
            bytes.removeFirst(end)
        }
    }
}

final class SplashEngine: @unchecked Sendable {
    private let tokenizer: SplashTokenizer
    private let child: SplashChild
    let contextSize: Int
    var samplingDefaults: SplashSampling { tokenizer.samplingDefaults }
    private var stops = Set<Int32>()
    private let lane = NSLock()
    private var nextID: UInt64 = 1

    init(package: SplashPackage, contextSize: Int) throws {
        guard (1...1_048_576).contains(contextSize) else { throw SplashEngineError.invalid("Invalid Splash context size.") }
        self.contextSize = contextSize
        tokenizer = try SplashTokenizer(package.target)
        child = try SplashChild(root: package.root, context: contextSize)
        let deadline = SplashChild.now + 300
        while true {
            let (kind, data) = try Wire.receive(child, until: deadline)
            if kind == 0x10a {
                guard data.u32(4) > 0, data.u32(0) <= data.u32(4) else { throw SplashEngineError.frame }
                continue
            }
            if kind == 0x109 {
                guard data.count == 26 + data.u32(22) else { throw SplashEngineError.frame }
                throw SplashEngineError.transport("Splash could not start (kind \(data[0]), required bytes \(data.u64(2)), budget bytes \(data.u64(10))).")
            }
            guard kind == 0x100, data.u32(0) == 1, data.u32(4) == contextSize,
                  data[8] == 0, data.u32(9) == tokenizer.count, data.u32(13) > 0,
                  data.u32(17) > 0, data.count == 21 + 4 * data.u32(17) else {
                throw SplashEngineError.transport("Splash READY did not confirm the exact text-only model, context and single slot.")
            }
            for i in 0..<data.u32(17) {
                let stop = data.u32(21 + 4 * i)
                guard stop < tokenizer.count else { throw SplashEngineError.frame }
                stops.insert(Int32(stop))
            }
            break
        }
    }

    var isRunning: Bool { child.isRunning }
    func stop() { child.stop() }

    func prepare(messages: [[String: Any]], tools: [[String: Any]], thinking: Bool, preserveThinking: Bool? = nil) throws -> SplashPrompt {
        // Every top-level key becomes a template variable; an absent one keeps the template's default.
        var inputs: [String: Any] = ["messages": messages, "tools": tools]
        inputs["preserve_thinking"] = preserveThinking
        let json = try JSONSerialization.data(withJSONObject: inputs, options: [.sortedKeys])
        return try json.withUnsafeBytes { raw in
            try tokenizer.result(splash_prepare(tokenizer.handle, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, thinking))
        }
    }

    func tokenize(_ text: String) throws -> [Int32] {
        var text = text
        return try text.withUTF8 { try tokenizer.result(splash_tokenize(tokenizer.handle, $0.baseAddress, $0.count)).tokens }
    }

    func generate(tokens: [Int32], maxTokens: Int, sampling s: SplashSampling, thinking: SplashThinking? = nil, cachePrompt: Bool = true,
                  cancelled: () -> Bool, onProgress: ((Int, UInt64) throws -> Void)? = nil,
                  onControl: ((String) throws -> Void)? = nil,
                  onText: (String) throws -> Void) throws -> SplashMetrics {
        guard lane.try() else { throw SplashEngineError.rejected }
        defer { lane.unlock() }
        guard child.isRunning else { throw SplashEngineError.transport("Splash engine is not running.") }
        guard !tokens.isEmpty, maxTokens > 0, maxTokens <= contextSize - tokens.count,
              thinking.map({ (1...maxTokens).contains($0.budget) }) ?? true,
              tokens.allSatisfy({ $0 >= 0 && $0 < tokenizer.count }) else {
            throw SplashEngineError.invalid("Invalid token IDs or request exceeds the Splash context.")
        }
        guard s.temperature.isFinite, s.temperature == 0 || s.temperature >= Float.leastNormalMagnitude,
              s.topP > 0, s.topP <= 1, (0...1).contains(s.minP), UInt32(exactly: s.topK) != nil,
              abs(s.presencePenalty) <= 2, abs(s.frequencyPenalty) <= 2, s.repetitionPenalty.isFinite, s.repetitionPenalty > 0 else {
            throw SplashEngineError.invalid("Invalid native Splash sampling parameters.")
        }
        guard !cancelled() else { throw SplashEngineError.cancelled }
        let id = nextID; nextID += 1
        let timeout: UInt64 = 3_600_000_000
        let deadline = SplashChild.now + Double(timeout) / 1e6
        var frame = Wire.header(1, 118 + 4 * (tokens.count + (thinking == nil ? 0 : 1)))
        frame.integer(id); frame.integer(UInt8(1)); frame.integer(UInt8(0)) // normal priority, unconstrained
        frame.integer(UInt64(Date().timeIntervalSince1970 * 1e6) + timeout); frame.integer(timeout)
        frame.integer(UInt32(maxTokens)); frame.integer(UInt32(tokens.count)); frame.integer(UInt32(0)) // no images
        frame.integer(s.temperature.bitPattern); frame.integer(s.topP.bitPattern); frame.integer(UInt32(s.topK))
        for value in [s.presencePenalty, s.frequencyPenalty, s.repetitionPenalty, s.minP] { frame.integer(value.bitPattern) }
        // Flags: return prefill progress, and strict thinking for a reply that starts in reasoning.
        frame.integer(s.seed); frame.integer(UInt32(0)); frame.integer(UInt32(0)); frame.integer(UInt32(thinking == nil ? 2 : 6))
        frame.integer(cachePrompt ? 0 : UInt64.random(in: 1 ... .max)); frame.integer(cachePrompt ? 0 : UInt64.random(in: 1 ... .max))
        if let thinking { // budget, one end token, and the other token that ends thinking
            frame.integer(UInt32(thinking.budget)); frame.integer(UInt32(1))
            frame.integer(UInt32(thinking.mayCallTools ? tokenizer.toolCall : tokenizer.endThink))
        } else { frame.integer(UInt32.max); frame.integer(UInt32(0)); frame.integer(UInt32(0)) }
        frame.integer(UInt32(0)) // no shared prompt head
        tokens.withUnsafeBytes { frame.append(contentsOf: $0) } // arm64 macOS is little-endian
        if thinking != nil { frame.integer(UInt32(tokenizer.endThink)) }

        var terminal = false
        defer { if !terminal { child.stop() } } // partial outbound/inbound frame: never reuse the lane
        try child.write(frame, until: SplashChild.now + 120) {
            if cancelled() { throw SplashEngineError.cancelled }
        }
        var cancelDeadline: Double?, callbackError: Error?
        func checkCancel() throws {
            if let cancelDeadline {
                if SplashChild.now >= cancelDeadline { throw SplashEngineError.transport("Splash did not acknowledge cancellation.") }
            } else if callbackError != nil || cancelled() {
                var cancel = Wire.header(2, 8); cancel.integer(id)
                cancelDeadline = SplashChild.now + 5
                try child.write(cancel, until: SplashChild.now + 5)
            }
        }
        var cached: Int?, emitted = 0, firstBatch = 0, lastDecodeUS: UInt64 = 0
        var progress = -1, progressUS: UInt64 = 0, decoder = PieceDecoder()
        while true {
            let (kind, b) = try Wire.receive(child, until: min(deadline, SplashChild.now + 120), tick: checkCancel)
            if kind == 0x105 {
                guard b.count == 27 + b.u32(19) + b.u32(23), b[1] <= 1 else { throw SplashEngineError.frame }
                if b[0] == 1, b.u64(6) == id { terminal = true; throw callbackError ?? SplashEngineError.rejected }
                throw SplashEngineError.transport("The native Splash engine reported an unhealthy session.")
            }
            guard b.count >= 8, b.u64(0) == id else { throw SplashEngineError.frame }
            switch kind {
            case 0x101:
                guard cached == nil, b.u32(8) == 0, b.u32(12) <= b.u32(16), b.u32(16) <= tokens.count,
                      b[20] <= 2, b[21] <= 1, b[22] <= 3 else { throw SplashEngineError.frame }
                cached = b.u32(12)
            case 0x108:
                guard let cached, emitted == 0, (cached...tokens.count).contains(b.u32(8)), b.u32(8) > progress,
                      b.u64(12) >= progressUS else { throw SplashEngineError.frame }
                progress = b.u32(8); progressUS = b.u64(12)
            case 0x102:
                let count = b.u32(12)
                guard cached != nil, count > 0, b.count == 24 + count * 4,
                      b.u32(8) == emitted, count <= maxTokens - emitted else { throw SplashEngineError.frame }
                let elapsed = b.u64(16 + count * 4)
                guard elapsed >= lastDecodeUS else { throw SplashEngineError.frame }
                lastDecodeUS = elapsed
                if emitted == 0 { firstBatch = count }
                emitted += count
                for i in 0..<count {
                    let token = b.u32(16 + i * 4)
                    guard token < tokenizer.count else { throw SplashEngineError.frame }
                    let id = Int32(token)
                    guard cancelDeadline == nil, !stops.contains(id) else { continue }
                    if let onControl, let marker = tokenizer.channels[id] {
                        // Only a real control ID changes channels. A sequence of ordinary
                        // tokens spelling e.g. "<tool_call>" remains literal text.
                        do { try decoder.emit(final: true, onText); try onControl(marker) }
                        catch { callbackError = error; try checkCancel() }
                    } else {
                        try decoder.append(id, using: tokenizer.handle)
                    }
                }
                if cancelDeadline == nil {
                    do { try decoder.emit(onText); try onProgress?(emitted, elapsed) }
                    catch { callbackError = error; try checkCancel() }
                }
            case 0x104:
                let reason = b[8], bounded = b[9]
                guard b.u32(10) == tokens.count, b.u32(14) == emitted, reason <= 2, bounded <= 1,
                      bounded == 0 || reason == 1, reason != 1 || (bounded == 1 ? emitted < maxTokens : emitted == maxTokens),
                      cached != nil || (cancelDeadline != nil && reason == 2 && emitted == 0),
                      b.u32(50) <= b.u32(46), b.u32(54) <= b.u32(46), b.u32(58) == 0 else { throw SplashEngineError.frame }
                terminal = true
                if let callbackError { throw callbackError }
                guard reason != 2, cancelDeadline == nil else { throw SplashEngineError.cancelled }
                try decoder.emit(final: true, onText)
                return SplashMetrics(promptTokens: tokens.count, cachedTokens: cached ?? 0, generatedTokens: emitted, firstBatchTokens: firstBatch,
                                     promptMS: Double(b.u64(18)) / 1000, decodeMS: Double(b.u64(26)) / 1000, wallMS: Double(b.u64(34)) / 1000,
                                     draftedTokens: b.u32(46), acceptedDraftTokens: b.u32(50), draftCycles: b.u32(54), deduplicatedTokens: b.u32(42),
                                     finishReason: reason == 0 ? "stop" : "length")
            default: throw SplashEngineError.frame
            }
        }
    }
}
