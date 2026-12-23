import Foundation

struct SplashMetrics {
    // `cachedTokens` is where the request resumed; `matchedTokens` the prompt's cached KV, which
    // reaches further when the state to resume there had been evicted.
    let promptTokens, cachedTokens, matchedTokens, generatedTokens, firstBatchTokens: Int
    let promptMS, decodeMS, wallMS: Double
    let draftedTokens, acceptedDraftTokens, draftCycles, deduplicatedTokens: Int
    let finishReason: String

    // One client prompt, two native decodes. Neither first batch contributes to decode rate.
    func adding(_ retry: SplashMetrics) -> SplashMetrics {
        SplashMetrics(promptTokens: promptTokens, cachedTokens: cachedTokens, matchedTokens: matchedTokens,
                      generatedTokens: generatedTokens + retry.generatedTokens, firstBatchTokens: firstBatchTokens + retry.firstBatchTokens,
                      promptMS: promptMS + retry.promptMS, decodeMS: decodeMS + retry.decodeMS, wallMS: wallMS + retry.wallMS,
                      draftedTokens: draftedTokens + retry.draftedTokens, acceptedDraftTokens: acceptedDraftTokens + retry.acceptedDraftTokens,
                      draftCycles: draftCycles + retry.draftCycles, deduplicatedTokens: deduplicatedTokens + retry.deduplicatedTokens,
                      finishReason: retry.finishReason)
    }
}

// The native terminal frame accounts for the entire rejected batch, including tokens already
// in flight when the parser cancelled it. Only then can the same lane serve a correction.
struct SplashRejectedCall: Error {
    let failure: SplashToolFailure
    let stats: SplashMetrics
}

final class SplashGeneration {
    let prompt: SplashPrompt, limit: Int, previous: SplashMetrics?
    private var projection: SplashProjection
    private let output: (String, Bool) throws -> Void

    private init(prompt: SplashPrompt, limit: Int, previous: SplashMetrics?, schemas: [String: SplashObject]?,
                 output: @escaping (String, Bool) throws -> Void) {
        self.prompt = prompt; self.limit = limit; self.previous = previous; self.output = output
        projection = SplashProjection(thinking: prompt.startsThinking, schemas: schemas, requireOffered: previous != nil)
    }

    // The client may already have the first attempt's preamble. Only a validated replacement
    // batch may follow it, never a second answer or a second reasoning stream.
    private func emit(_ piece: (content: String, reasoning: String)) throws {
        guard previous == nil else { return }
        if !piece.reasoning.isEmpty { try output(piece.reasoning, true) }
        if !piece.content.isEmpty { try output(piece.content, false) }
    }
    func control(_ tag: String) throws { try emit(projection.control(tag)) }
    func text(_ piece: String) throws { try emit(projection.push(piece)) }

    static func run(prompt: SplashPrompt, limit: Int, context: Int, schemas: [String: SplashObject]?,
                    cancelled: () -> Bool, correct: (String) throws -> SplashPrompt,
                    output: @escaping (String, Bool) throws -> Void,
                    generate: (SplashGeneration) throws -> SplashMetrics) throws -> (stats: SplashMetrics, calls: [SplashObject]) {
        func attempt(_ input: SplashPrompt, _ budget: Int, previous: SplashMetrics? = nil) throws -> (SplashMetrics, [SplashObject]) {
            guard !cancelled() else { throw CancellationError() }
            let turn = SplashGeneration(prompt: input, limit: budget, previous: previous, schemas: schemas, output: output)
            let stats = try generate(turn)
            let truncated = stats.finishReason == "length"
            do { try turn.emit((turn.projection.finish(truncated: truncated), "")) }
            catch let failure as SplashToolFailure { throw SplashRejectedCall(failure: failure, stats: stats) }
            // A length cutoff invalidates the entire batch, even previously closed calls.
            let calls = truncated ? [] : turn.projection.calls
            guard let previous else { return (stats, calls) }
            guard !calls.isEmpty else { throw SplashToolFailure.noReplacement }
            return (previous.adding(stats), calls)
        }

        do { return try attempt(prompt, limit) }
        catch let rejected as SplashRejectedCall {
            let failure = rejected.failure, remaining = limit - rejected.stats.generatedTokens
            guard !cancelled() else { throw CancellationError() }
            guard schemas?.isEmpty == false, remaining > 0, failure != .tooMany, failure != .tooLarge else { throw failure }
            let input = try correct("The previous tool batch was rejected (\(failure.rawValue)). No calls ran. Return only the corrected tool calls for the original request, using the offered functions, required parameters and declared types. Close every tag. Do not repeat the explanation.")
            let budget = min(remaining, context - input.tokens.count)
            guard budget > 0 else { throw failure }
            fputs("splash-worker: invalid tool call: \(failure.rawValue); retrying once\n", stderr)
            do { return try attempt(input, budget, previous: rejected.stats) }
            catch let second as SplashRejectedCall { throw second.failure }
        }
    }
}
