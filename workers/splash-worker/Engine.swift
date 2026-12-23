import CryptoKit
import Foundation

private extension SplashImage {
    func valid(in prompt: [Int32], after end: Int, pad: Int32) -> Bool {
        guard (2...16_384).contains(gridHeight), (2...16_384).contains(gridWidth),
              gridHeight.isMultiple(of: 2), gridWidth.isMultiple(of: 2),
              gridHeight * gridWidth <= 16_384, tokens == gridHeight * gridWidth / 4,
              pixels.count == tokens * 32 * 32 * 3,
              offset >= end, offset <= prompt.count - tokens else { return false }
        return prompt[offset..<(offset + tokens)].allSatisfy { $0 == pad }
    }

    func appendSpan(to frame: inout Data) {
        frame.integer(UInt32(offset)); frame.integer(UInt32(tokens))
        frame.integer(UInt32(gridHeight)); frame.integer(UInt32(gridWidth))
        // Qwen's cache identity is the first 128 bits of SHA256(LE grid dimensions || RGB).
        var digest = SHA256()
        digest.update(data: frame.suffix(8))
        digest.update(data: pixels)
        frame.integer(UInt64(0)) // No padding: content height and width are both zero.
        digest.finalize().withUnsafeBytes { frame.append(contentsOf: $0.prefix(16)) }
    }
}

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

private final class SplashTokenizer {
    let handle: OpaquePointer
    let count: Int
    private(set) var channels = [Int32: String]()
    private(set) var endThink: Int32 = -1, toolCall: Int32 = -1
    // The template opens every message with this token and its role; -1 where the vocabulary differs.
    private let turn: Int32, systemRole: Int32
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
        turn = splash_single_special(handle, "<|im_start|>")
        systemRole = "system".withCString { text in
            guard let role = splash_tokenize(handle, text, 6) else { return -1 }
            defer { splash_tokens_free(role) }
            return splash_tokens_count(role) == 1 ? splash_tokens_data(role)[0] : -1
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
    func chat(_ pointer: OpaquePointer?) throws -> SplashPrompt {
        let rendered = try result(pointer)
        return SplashPrompt(chat: rendered.tokens, startsThinking: rendered.startsThinking, turn: turn, systemRole: systemRole)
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
    private let inbox: SplashInbox
    private let writing = NSLock()
    let contextSize: Int
    let hasVision: Bool
    let imagePad: Int32
    var samplingDefaults: SplashSampling { tokenizer.samplingDefaults }
    private var stops = Set<Int32>()
    private let residents: Int

    init(package: SplashPackage, contextSize: Int, lanes: Int, hasVision: Bool) throws {
        guard (1...1_048_576).contains(contextSize) else { throw SplashEngineError.invalid("Invalid Splash context size.") }
        self.contextSize = contextSize
        residents = SplashContextPreference.residents(lanes: lanes)
        tokenizer = try SplashTokenizer(package.target)
        self.hasVision = hasVision
        imagePad = hasVision ? splash_single_special(tokenizer.handle, "<|image_pad|>") : -1
        if hasVision {
            guard imagePad >= 0, imagePad < tokenizer.count else {
                throw SplashEngineError.invalid("Missing image pad token in the Splash vision vocabulary.")
            }
        }
        let child = try SplashChild(root: package.root, context: contextSize, lanes: lanes, hasVision: hasVision)
        self.child = child
        let deadline = SplashLink.now + 300
        while true {
            let (kind, data) = try SplashWire.receive(child.link, until: deadline)
            if kind == 0x10a {
                guard data.u32(4) > 0, data.u32(0) <= data.u32(4) else { throw SplashEngineError.frame }
                continue
            }
            if kind == 0x109 {
                guard data.count == 26 + data.u32(22) else { throw SplashEngineError.frame }
                throw SplashEngineError.transport("Splash could not start (kind \(data[0]), required bytes \(data.u64(2)), budget bytes \(data.u64(10))).")
            }
            guard kind == 0x100, data.u32(0) == residents, data.u32(4) == contextSize,
                  data[8] == (hasVision ? 1 : 0), data.u32(9) == tokenizer.count, data.u32(13) > 0,
                  data.u32(17) > 0, data.count == 21 + 4 * data.u32(17) else {
                throw SplashEngineError.transport("Splash READY did not confirm the model, vision support, context and lanes.")
            }
            for i in 0..<data.u32(17) {
                let stop = data.u32(21 + 4 * i)
                guard stop < tokenizer.count else { throw SplashEngineError.frame }
                stops.insert(Int32(stop))
            }
            break
        }
        // A stream that can no longer be read is never reused: stop the engine with it.
        inbox = SplashInbox(child.link) { [weak child] in child?.stop() }
    }

    /// One whole frame at a time, from whichever request's thread. The engine reads its input on
    /// a thread of its own, so a write waits only on an engine that has stopped serving.
    private func send(_ frame: Data, pixels: Data? = nil, within seconds: Double) throws {
        writing.lock(); defer { writing.unlock() }
        let deadline = SplashLink.now + seconds
        do {
            try child.link.write(frame, until: deadline)
            if let pixels { try child.link.write(pixels, until: deadline) }
        }
        catch { child.stop(); throw error } // a partial frame desynchronizes every request
    }

    var isRunning: Bool { child.isRunning }
    func stop() { child.stop() }

    func prepare(messages: [[String: Any]], tools: [[String: Any]], thinking: Bool, preserveThinking: Bool? = nil) throws -> SplashPrompt {
        // Every top-level key becomes a template variable; an absent one keeps the template's default.
        var inputs: [String: Any] = ["messages": messages, "tools": tools]
        inputs["preserve_thinking"] = preserveThinking
        let json = try JSONSerialization.data(withJSONObject: inputs, options: [.sortedKeys])
        return try json.withUnsafeBytes { raw in
            try tokenizer.chat(splash_prepare(tokenizer.handle, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, thinking))
        }
    }

    func tokenize(_ text: String) throws -> [Int32] {
        var text = text
        return try text.withUTF8 { try tokenizer.result(splash_tokenize(tokenizer.handle, $0.baseAddress, $0.count)).tokens }
    }

    /// `onAccepted` runs once, before any text: when the engine starts the request, or has held it
    /// `verdictSeconds` without refusing it. A request the engine refuses sooner never reaches it.
    static let verdictSeconds = 1.0
    func generate(_ prompt: SplashPrompt, images: [SplashImage] = [], maxTokens: Int, sampling s: SplashSampling, thinking: SplashThinking? = nil, cachePrompt: Bool = true,
                  cancelled: () -> Bool, onAccepted: (() throws -> Void)? = nil, onProgress: ((Int, UInt64) throws -> Void)? = nil,
                  onControl: ((String) throws -> Void)? = nil,
                  onText: (String) throws -> Void) throws -> SplashMetrics {
        let tokens = prompt.tokens
        guard child.isRunning else { throw SplashEngineError.transport("Splash engine is not running.") }
        guard !tokens.isEmpty, maxTokens > 0, maxTokens <= contextSize - tokens.count,
              thinking.map({ (1...maxTokens).contains($0.budget) }) ?? true,
              tokens.allSatisfy({ $0 >= 0 && $0 < tokenizer.count }) else {
            throw SplashEngineError.invalid("Invalid token IDs or request exceeds the Splash context.")
        }
        guard images.isEmpty || (hasVision && images.count <= SplashWire.maxImages) else {
            throw SplashEngineError.invalid("This Splash package cannot serve the requested images.")
        }
        var end = 0
        for image in images {
            guard image.valid(in: tokens, after: end, pad: imagePad) else {
                throw SplashEngineError.invalid("Invalid Splash image span or RGB grid.")
            }
            end = image.offset + image.tokens
        }
        guard s.temperature.isFinite, s.temperature == 0 || s.temperature >= Float.leastNormalMagnitude,
              s.topP > 0, s.topP <= 1, (0...1).contains(s.minP), UInt32(exactly: s.topK) != nil,
              abs(s.presencePenalty) <= 2, abs(s.frequencyPenalty) <= 2, s.repetitionPenalty.isFinite, s.repetitionPenalty > 0 else {
            throw SplashEngineError.invalid("Invalid native Splash sampling parameters.")
        }
        guard !cancelled() else { throw SplashEngineError.cancelled }
        let id = try inbox.open()
        var terminal = false
        // A request the engine has not ended leaves its lane and the stream in an unknown state.
        defer { inbox.close(id); if !terminal { child.stop() } }
        let timeout: UInt64 = 3_600_000_000
        let deadline = SplashLink.now + Double(timeout) / 1e6
        var frame = SplashWire.header(1, 122 + 4 * (tokens.count + (thinking == nil ? 0 : 1)) + 40 * images.count)
        frame.integer(id); frame.integer(UInt8(1)); frame.integer(UInt8(0)) // normal priority, unconstrained
        frame.integer(UInt64(Date().timeIntervalSince1970 * 1e6) + timeout); frame.integer(timeout)
        frame.integer(UInt32(maxTokens)); frame.integer(UInt32(tokens.count)); frame.integer(UInt32(images.count))
        frame.integer(s.temperature.bitPattern); frame.integer(s.topP.bitPattern); frame.integer(UInt32(s.topK))
        for value in [s.presencePenalty, s.frequencyPenalty, s.repetitionPenalty, s.minP] { frame.integer(value.bitPattern) }
        // Flags: return prefill progress, and strict thinking for a reply that starts in reasoning.
        frame.integer(s.seed); frame.integer(UInt32(0)); frame.integer(UInt32(prompt.opening)); frame.integer(UInt32(thinking == nil ? 2 : 6))
        frame.integer(cachePrompt ? 0 : UInt64.random(in: 1 ... .max)); frame.integer(cachePrompt ? 0 : UInt64.random(in: 1 ... .max))
        if let thinking { // budget, one end token, and the other token that ends thinking
            frame.integer(UInt32(thinking.budget)); frame.integer(UInt32(1))
            frame.integer(UInt32(thinking.mayCallTools ? tokenizer.toolCall : tokenizer.endThink))
        } else { frame.integer(UInt32.max); frame.integer(UInt32(0)); frame.integer(UInt32(0)) }
        frame.integer(UInt32(prompt.head))
        frame.integer(UInt32(0)) // No self-opening thinking tokens: Qwen4's template opens the block.
        tokens.withUnsafeBytes { frame.append(contentsOf: $0) } // arm64 macOS is little-endian
        for image in images { image.appendSpan(to: &frame) }
        if thinking != nil { frame.integer(UInt32(tokenizer.endThink)) }

        try send(frame, within: 120)
        let sentAt = SplashLink.now
        var cancel = SplashCancel(), callbackError: Error?, accepted = false
        func cancelIfAsked() throws {
            guard callbackError != nil || cancelled() else { return }
            try cancel.send {
                var frame = SplashWire.header(2, 8); frame.integer(id)
                try send(frame, within: 5)
            }
        }
        func accept() throws {
            guard !accepted, cancel.sent == nil else { return }
            accepted = true
            do { try onAccepted?() } catch { callbackError = error; try cancelIfAsked() }
        }
        var cached: Int?, matched = 0, emitted = 0, firstBatch = 0, lastDecodeUS: UInt64 = 0
        var progress = -1, progressUS: UInt64 = 0, decoder = PieceDecoder()
        while true {
            try cancelIfAsked()
            let frames = try inbox.take(id, wait: 0.1)
            if frames.isEmpty {
                // Only a request with nothing queued can be out of time: an acknowledgement that
                // arrived while CANCEL waited to be written is read before any clock.
                if cancel.unanswered(silence: inbox.silence) { throw SplashEngineError.transport("Splash did not acknowledge cancellation.") }
                // The engine reports prefill progress and tokens as it works: none for any request is a stall.
                guard SplashLink.now < deadline && inbox.silence < 120 else { throw SplashEngineError.transport("Splash engine timed out.") }
                // Held without a verdict, as when it waits for another request's memory: the request stands.
                if SplashLink.now - sentAt >= Self.verdictSeconds { try accept() }
            }
            for (kind, b) in frames {
                switch kind {
                case 0x105: // the engine ended this request alone, and says why
                    terminal = true
                    throw callbackError ?? SplashRefusal(code: String(decoding: b[27..<(27 + b.u32(19))], as: UTF8.self), retryable: b[1] == 1,
                                                         promptTokens: tokens.count, fitsTokens: b[14] == 0 ? 0 : b.u32(15))
                case 0x10b: // Start or resume needs only the images it could not restore.
                    try SplashWire.respondToPixels(b, imageCount: images.count) { index in
                        try cancelIfAsked()
                        return cancel.sent == nil ? images[index].pixels : nil
                    } send: { header, pixels in
                        try send(header, pixels: pixels, within: 120)
                    }
                case 0x101:
                    guard cached == nil, b.u32(8) < residents, b.u32(12) <= b.u32(16), b.u32(16) <= tokens.count,
                          b[20] <= 2, b[21] <= 1, b[22] <= 3 else { throw SplashEngineError.frame }
                    cached = b.u32(12); matched = b.u32(16)
                    try accept()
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
                        guard cancel.sent == nil, !stops.contains(id) else { continue }
                        if let onControl, let marker = tokenizer.channels[id] {
                            // Only a real control ID changes channels. A sequence of ordinary
                            // tokens spelling e.g. "<tool_call>" remains literal text.
                            do { try decoder.emit(final: true, onText); try onControl(marker) }
                            catch { callbackError = error; try cancelIfAsked() }
                        } else {
                            try decoder.append(id, using: tokenizer.handle)
                        }
                    }
                    if cancel.sent == nil {
                        do { try decoder.emit(onText); try onProgress?(emitted, elapsed) }
                        catch { callbackError = error; try cancelIfAsked() }
                    }
                case 0x104:
                    let reason = b[8], bounded = b[9]
                    guard b.u32(10) == tokens.count, b.u32(14) == emitted, reason <= 2, bounded <= 1,
                          bounded == 0 || reason == 1, reason != 1 || (bounded == 1 ? emitted < maxTokens : emitted == maxTokens),
                          cached != nil || (cancel.sent != nil && reason == 2 && emitted == 0),
                          b.u32(50) <= b.u32(46), b.u32(54) <= b.u32(46), b.u32(58) == 0 else { throw SplashEngineError.frame }
                    terminal = true
                    let stats = SplashMetrics(promptTokens: tokens.count, cachedTokens: cached ?? 0, matchedTokens: matched, generatedTokens: emitted, firstBatchTokens: firstBatch,
                                              promptMS: Double(b.u64(18)) / 1000, decodeMS: Double(b.u64(26)) / 1000, wallMS: Double(b.u64(34)) / 1000,
                                              draftedTokens: b.u32(46), acceptedDraftTokens: b.u32(50), draftCycles: b.u32(54), deduplicatedTokens: b.u32(42),
                                              finishReason: reason == 0 ? "stop" : "length")
                    do {
                        if let callbackError { throw callbackError }
                        guard reason != 2, cancel.sent == nil else { throw SplashEngineError.cancelled }
                        try decoder.emit(final: true, onText)
                    } catch let failure as SplashToolFailure {
                        throw SplashRejectedCall(failure: failure, stats: stats)
                    }
                    return stats
                default: throw SplashEngineError.frame
                }
            }
        }
    }
}
